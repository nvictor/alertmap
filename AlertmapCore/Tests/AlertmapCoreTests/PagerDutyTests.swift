import Foundation
import Testing

@testable import AlertmapCore

private func pagerDutyScope(_ matchers: [Matcher]) -> Scope {
    Scope(name: "PD", source: .pagerDuty, matchers: matchers)
}

private func valid(_ matchers: [Matcher] = [Matcher(label: "team_id", value: "PTEAMSHOP")]) throws -> ValidatedScope {
    try pagerDutyScope(matchers).validated(for: AppInfo.dialect)
}

@Suite struct PagerDutyScopeTests {
    @Test func onlyServerSideFiltersThatNarrowAreAccepted() {
        func check(_ matchers: [Matcher], _ error: ScopeError) {
            #expect(throws: error) { try pagerDutyScope(matchers).validated(for: AppInfo.dialect) }
        }
        check([], .noMatchers)
        check([Matcher(label: "urgency", value: "high")], .unrestricted)
        check([Matcher(label: "namespace", value: "a")], .invalidLabel("namespace"))
        check([Matcher(label: "service_id", op: .regex, value: "P.+")], .unsupportedOperator(label: "service_id"))
        check([Matcher(label: "service_id", value: "")], .invalidValue(label: "service_id"))
        check([Matcher(label: "urgency", value: "urgent")], .invalidValue(label: "urgency"))
    }

    @Test func sourceSurvivesTheScopesFile() throws {
        let store = ScopeStore(url: URL(fileURLWithPath: "/dev/null"))
        let scope = pagerDutyScope([Matcher(label: "service_id", value: "PBATCH")])
        let loaded = try store.decode(store.encode([scope]), dialect: AppInfo.dialect)
        #expect(loaded.first?.source == .pagerDuty)
        #expect(loaded.first?.address == "api.pagerduty.com")
    }
}

@Suite struct PagerDutyClientTests {
    private let mock = PagerDuty(transport: MockPagerDuty(now: { now }), apiKey: { "mock" })

    @Test func mockAppliesScopeFilters() async throws {
        #expect(try await mock.alerts(valid()).count == 17)
        #expect(try await mock.alerts(valid([Matcher(label: "service_id", value: "PBATCH")])).count == 2)
        let urgent = try await mock.alerts(valid([Matcher(label: "team_id", value: "PTEAMSHOP"), Matcher(label: "urgency", value: "high")]))
        #expect(urgent.count == 12)
        for scope in MockPagerDuty.scopes {
            #expect(try await !mock.alerts(scope.validated(for: AppInfo.dialect)).isEmpty)
        }
    }

    @Test func incidentsBecomeAlerts() async throws {
        let alerts = try await mock.alerts(valid())
        let first = try #require(alerts.first)
        #expect(first.name == "Payment authorizations failing")
        #expect(first.labels["service"] == "Payments API" && first.labels["severity"] == "P1")
        #expect(first.state == .active && first.startsAt == now.addingTimeInterval(-1800))
        let unprioritized = try #require(alerts.first { $0.name == "Cart latency above SLO" })
        #expect(SeverityConfig().tier(unprioritized) == .critical)

        // Acknowledged incidents are still open: they keep their severity.
        let acknowledged = alerts.filter { $0.name == "Elevated 5xx rate" }
        var settings = MapSettings().resolved(for: .pagerDuty)
        #expect(TreeBuilder.score(acknowledged, settings, largest: 2, now: now).value == 0.5)
        settings.mode = .state
        #expect(TreeBuilder.score(acknowledged, settings, largest: 2, now: now).text == "acknowledged")
        #expect(settings.grouping == ["service"])
        let snapshot = Snapshot(alerts: acknowledged, fetchedAt: now, scopeKey: "k", source: .pagerDuty)
        #expect(TreeBuilder.build(snapshot, settings: settings, name: "PD").leaves().first?.detail == "2 incidents · acknowledged")
    }

    @Test func followsPagesWithTheKeyInAHeader() async throws {
        let transport = MockTransport { url in
            let last = url.absoluteString.contains("offset=100")
            let id = last ? "B" : "A"
            return (Data(#"{"incidents":[{"id":"\#(id)","title":"t","status":"triggered"}],"more":\#(!last)}"#.utf8), 200)
        }
        let alerts = try await PagerDuty(transport: transport, apiKey: { "k" }).alerts(valid())
        #expect(alerts.map(\.fingerprint) == ["A", "B"])
        #expect(transport.requests.count == 2)
        #expect(transport.requests[0].query()?.contains("team_ids%5B%5D=PTEAMSHOP") == true)
        #expect(transport.requests.allSatisfy { $0.host() == "api.pagerduty.com" && !$0.absoluteString.contains("token") })
        #expect(transport.headers.first?["Authorization"] == "Token token=k")
    }

    @Test func resolvedIncidentsAreBoundedByResolutionTime() async throws {
        let day = now.addingTimeInterval(-24 * 3600)
        let recent = try await mock.alerts(valid(), resolvedSince: day, now: now)
        #expect(recent.count == 20)
        // Opened weeks ago, resolved today.
        #expect(recent.contains { $0.name == "Certificate rotation overdue" && $0.state == .resolved })
        // Opened further back than the search goes.
        #expect(!recent.contains { $0.name == "Retired host still paging" })
        let batch = try valid([Matcher(label: "service_id", value: "PBATCH")])
        #expect(try await mock.alerts(batch, resolvedSince: day, now: now).count == 2)
        #expect(try await mock.alerts(batch, resolvedSince: now.addingTimeInterval(-168 * 3600), now: now).count == 3)
    }

    @Test func resolvedPagingStopsAtTheCutoff() async throws {
        let transport = MockTransport { url in
            guard url.absoluteString.contains("resolved") else { return (Data(#"{"incidents":[],"more":false}"#.utf8), 200) }
            let old = #"{"id":"A","title":"t","status":"resolved","resolved_at":"2000-01-01T00:00:00Z"}"#
            return (Data(#"{"incidents":[\#(old)],"more":true}"#.utf8), 200)
        }
        let client = PagerDuty(transport: transport, apiKey: { "k" })
        #expect(try await client.alerts(valid(), resolvedSince: now).isEmpty)
        #expect(transport.requests.count == 2)
        #expect(transport.requests[1].query()?.contains("sort_by=resolved_at:desc") == true)
        #expect(transport.requests[0].query()?.contains("date_range=all") == true)
        #expect(transport.requests[1].query()?.contains("date_range") == false)
        #expect(transport.requests[1].query()?.contains("since=") == true)
    }

    @Test func resolvedIncidentsNeverColorATileAsOpen() {
        let resolved = [Alert(fingerprint: "A", labels: ["severity": "P1"], startsAt: now, state: .resolved)]
        var settings = MapSettings()
        for mode in [MapMode.severity, .duration] {
            settings.mode = mode
            #expect(TreeBuilder.score(resolved, settings, largest: 1, now: now) == (nil, "resolved"))
        }
        settings.mode = .state
        #expect(TreeBuilder.score(resolved, settings, largest: 1, now: now) == (0, "resolved"))
    }

    @Test func resolvedWindowIsOptionalInSavedSettings() throws {
        var settings = MapSettings()
        let saved = try JSONEncoder().encode(settings)
        #expect(String(decoding: saved, as: UTF8.self).contains("pagerDutyResolvedMinutes") == false)
        #expect(try JSONDecoder().decode(MapSettings.self, from: saved).pagerDutyResolvedMinutes == nil)
        settings.pagerDutyResolvedMinutes = 15
        #expect(settings.resolved(for: .pagerDuty).queryKey == "resolved:15")
        #expect(settings.resolved(for: .alertmanager).queryKey == "")
    }

    @Test func failuresAreErrorsNotAnEmptyMap() async throws {
        func failure(_ transport: MockTransport, key: String? = "k") async -> PagerDutyError? {
            do {
                _ = try await PagerDuty(transport: transport, apiKey: { key }).alerts(valid())
                return nil
            } catch {
                return error as? PagerDutyError
            }
        }
        let unused = MockTransport(body: "{}")
        #expect(await failure(unused, key: nil) == .missingKey)
        #expect(unused.requests.isEmpty)
        #expect(await failure(MockTransport(body: "", status: 401)) == .unauthorized(status: 401))
        #expect(await failure(MockTransport(body: "", status: 429)) == .rateLimited)
        #expect(await failure(MockTransport(body: #"{"incidents":[],"more":true}"#)) == .tooMany(limit: 10_000))
        #expect(await failure(MockTransport(body: "[]")) != nil)
    }
}

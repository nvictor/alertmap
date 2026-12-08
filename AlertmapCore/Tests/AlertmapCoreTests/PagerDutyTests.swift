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

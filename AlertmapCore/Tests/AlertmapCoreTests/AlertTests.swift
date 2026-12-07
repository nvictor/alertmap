import Foundation
import Testing

@testable import AlertmapCore

/// The shape Alertmanager's `GET /api/v2/alerts` returns.
let alertsFixture = #"""
    [
      {
        "annotations": {"summary": "Pod is crash looping"},
        "endsAt": "2026-12-07T10:04:00.000Z",
        "fingerprint": "a1",
        "receivers": [{"name": "team-payments"}],
        "startsAt": "2026-12-07T08:00:00.123456789Z",
        "status": {"inhibitedBy": [], "mutedBy": [], "silencedBy": [], "state": "active"},
        "updatedAt": "2026-12-07T10:00:00.000Z",
        "generatorURL": "https://prom.example/graph?g0.expr=up",
        "labels": {"alertname": "KubePodCrashLooping", "namespace": "payments", "severity": "critical", "pod": "api-1"}
      },
      {
        "annotations": {},
        "fingerprint": "a2",
        "receivers": [{"name": "team-payments"}],
        "startsAt": "2026-12-07T09:30:00Z",
        "status": {"inhibitedBy": [], "silencedBy": ["s-1"], "state": "suppressed"},
        "generatorURL": "",
        "labels": {"alertname": "KubePodCrashLooping", "namespace": "payments", "severity": "critical", "pod": "api-2"}
      },
      {
        "fingerprint": "a3",
        "startsAt": "0001-01-01T00:00:00Z",
        "status": {"state": "active"},
        "labels": {"alertname": "Heartbeat", "namespace": "payments", "severity": "bogus"}
      },
      {
        "fingerprint": "a4",
        "startsAt": "2026-12-07T09:59:00+00:00",
        "status": {"state": "unprocessed"},
        "labels": {"alertname": "TargetDown", "namespace": "checkout", "severity": "Warning"}
      }
    ]
    """#

let now = ISO8601DateFormatter().date(from: "2026-12-07T10:00:00Z")!

func snapshot() throws -> Snapshot {
    Snapshot(alerts: try JSONDecoder().decode([Alert].self, from: Data(alertsFixture.utf8)), fetchedAt: now, scopeKey: "k")
}

@Suite struct AlertQueryTests {
    @Test func everyMatcherBecomesAnEncodedBackendFilter() throws {
        let valid = try scope([
            Matcher(label: "cluster", value: "prod-east"),
            Matcher(label: "namespace", op: .regex, value: "pay.+|check out"),
            Matcher(label: "team", op: .notEqual, value: "a&b=\"c\""),
        ]).validated(for: .labels)
        #expect(
            Alertmanager.alertsURL(valid).absoluteString
                == "http://localhost:9093/api/v2/alerts?active=true&silenced=true&inhibited=true&unprocessed=true"
                + "&filter=cluster%3D%22prod-east%22"
                + "&filter=namespace%3D~%22pay.%2B%7Ccheck%20out%22"
                + "&filter=team%21%3D%22a%26b%3D%5C%22c%5C%22%22")
    }

    @Test func connectsToTheChosenHostAndPort() throws {
        for (host, expected) in [("10.0.0.5", "10.0.0.5"), ("am.internal", "am.internal"), ("::1", "[::1]"), ("[::1]", "[::1]")] {
            let valid = try scope([Matcher(label: "a", value: "b")], host: host, port: 19093).validated(for: .labels)
            #expect(Alertmanager.alertsURL(valid).absoluteString.hasPrefix("http://\(expected):19093/api/v2/alerts?"))
        }
    }

    @Test func noQueryWithoutAValidScope() async throws {
        let transport = MockTransport(body: "[]")
        // A raw scope cannot be queried: `alerts` only takes a `ValidatedScope`, and validation refuses this one.
        #expect(throws: ScopeError.self) { try scope([]).validated(for: AppInfo.dialect) }
        #expect(transport.requests.isEmpty)

        let valid = try scope([Matcher(label: "namespace", value: "payments")]).validated(for: AppInfo.dialect)
        let loaded = try await Loader.load(client: Alertmanager(transport: transport), scope: valid, settings: MapSettings(), now: now)
        #expect(loaded.isEmpty)
        #expect(loaded.scopeKey == valid.key)
        #expect(transport.requests == [Alertmanager.alertsURL(valid)])
    }
}

@Suite struct AlertmanagerErrorTests {
    private func failure(_ client: Alertmanager) async throws -> Error? {
        let valid = try scope([Matcher(label: "namespace", value: "payments")]).validated(for: .labels)
        do {
            _ = try await client.alerts(valid)
            return nil
        } catch {
            return error
        }
    }

    @Test func failuresAreErrorsNotAnEmptyMap() async throws {
        let wrongShape = try await failure(Alertmanager(transport: MockTransport(body: #"{"message":"x"}"#)))
        #expect(wrongShape?.localizedDescription == "The response is not from Alertmanager")

        let notFound = try await failure(Alertmanager(transport: MockTransport(body: "nope", status: 404)))
        #expect(notFound as? AlertmanagerError == .rejected(status: 404, detail: "nope"))

        let huge = try await failure(Alertmanager(transport: MockTransport(body: "[    ]"), maxBytes: 2))
        #expect(huge as? AlertmanagerError == .tooLarge(megabytes: 0))
    }

    @Test func networkFailuresNameTheAddress() async throws {
        let slow = try await failure(Alertmanager(transport: MockTransport { _ in throw URLError(.timedOut) }))
        #expect(slow as? AlertmanagerError == .timedOut(address: "localhost:9093"))
        let down = try await failure(Alertmanager(transport: MockTransport { _ in throw URLError(.cannotConnectToHost) }))
        #expect(down?.localizedDescription == "Could not reach Alertmanager at localhost:9093")
        let cancelled = try await failure(Alertmanager(transport: MockTransport { _ in throw URLError(.cancelled) }))
        #expect(cancelled is CancellationError)
    }
}

@Suite struct AlertModelTests {
    @Test func decodesAlertmanagerAlerts() throws {
        let alerts = try snapshot().alerts
        #expect(alerts.count == 4)
        #expect(alerts[0].state == .active)
        #expect(alerts[0].startsAt == ISO8601DateFormatter().date(from: "2026-12-07T08:00:00Z"))
        #expect(alerts[0].receivers == ["team-payments"])
        #expect(alerts[0].value("receiver") == "team-payments")
        #expect(alerts[1].isSuppressed && alerts[1].silencedBy == ["s-1"] && alerts[1].generatorURL == nil)
        #expect(alerts[2].startsAt == nil)
        #expect(alerts[3].state == .unprocessed && alerts[3].startsAt != nil)
    }

    @Test func severityIsConfigurableAndUnknownStaysUnknown() throws {
        let alerts = try snapshot().alerts
        var config = SeverityConfig()
        #expect(config.tier(alerts[0]) == .critical)
        #expect(config.tier(alerts[2]) == nil)
        #expect(config.tier(alerts[3]) == .warning)
        config.label = "namespace"
        config.critical = ["Payments"]
        #expect(config.tier(alerts[0]) == .critical)
    }
}

@Suite struct AlertTreeTests {
    @Test func groupsByLabelsWithStableIdentities() throws {
        let snapshot = try snapshot()
        var settings = MapSettings()
        let tree = TreeBuilder.build(snapshot, settings: settings, name: "Scope")
        #expect(tree.count == 4)
        #expect(tree.children.map(\.name) == ["payments", "checkout"])
        let payments = tree.children[0]
        #expect(payments.children.map(\.name) == ["KubePodCrashLooping", "Heartbeat"])
        #expect(payments.children[0].count == 2)
        #expect(payments.score == 1)

        let again = TreeBuilder.build(snapshot, settings: settings, name: "Scope")
        #expect(again.leaves().map(\.id) == tree.leaves().map(\.id))
        let group = TreeBuilder.entity(payments.children[0].entityID!, in: snapshot, settings: settings)
        #expect(group?.alerts.map(\.fingerprint) == ["a1", "a2"])
        #expect(group?.path.map(\.value) == ["payments"])

        settings.grouping = []
        #expect(TreeBuilder.build(snapshot, settings: settings, name: "Scope").children.count == 3)
        settings.grouping = ["team"]
        #expect(TreeBuilder.build(snapshot, settings: settings, name: "Scope").children.map(\.name) == ["(no team)"])
    }

    @Test func modesColorTilesHonestly() throws {
        let alerts = try snapshot().alerts
        var settings = MapSettings()
        func score(_ subset: [Alert]) -> Double? { TreeBuilder.score(subset, settings, largest: 2, now: now).value }

        // Severity ignores suppressed alerts and never guesses.
        #expect(score([alerts[0], alerts[1]]) == 1)
        #expect(score([alerts[1]]) == nil)
        #expect(score([alerts[2]]) == nil)
        #expect(score([alerts[3]]) == 0.5)

        settings.mode = .state
        #expect(score([alerts[0], alerts[1]]) == 1)
        #expect(score([alerts[1]]) == 0)
        #expect(score([alerts[3]]) == 0.5)

        settings.mode = .duration
        #expect(score([alerts[0]])! > 0.5)
        #expect(score([alerts[2]]) == nil)
        #expect(TreeBuilder.score([alerts[0]], settings, largest: 2, now: now).text == "firing for 2h")

        settings.mode = .volume
        #expect(score([alerts[0], alerts[1]]) == 1)
    }

    @Test func notesAndCandidatesComeFromScopedDataOnly() throws {
        let snapshot = try snapshot()
        #expect(snapshot.notes(MapSettings()).count == 1)
        #expect(snapshot.groupingCandidates.prefix(3) == ["alertname", "namespace", "severity"])
        #expect(snapshot.groupingCandidates.last == "receiver")
        let demo = Demo.snapshot(now: now)
        #expect(TreeBuilder.build(demo, settings: MapSettings(), name: "Demo").count == demo.alerts.count)
        #expect((try? Demo.scope.validated(for: AppInfo.dialect)) != nil)
    }
}

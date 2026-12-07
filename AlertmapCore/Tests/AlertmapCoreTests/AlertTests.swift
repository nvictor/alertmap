import Foundation
import Testing

@testable import AlertmapCore

/// The shape Alertmanager's `GET /api/v2/alerts` returns, as gcx prints it.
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
        let arguments = AlertCommands.alerts(valid).arguments
        #expect(arguments.count == 7)
        #expect(arguments[0...1] == ["--agent", "api"])
        #expect(arguments[3...] == ["--context", "prod", "-o", "json"])
        #expect(
            arguments[2]
                == "/api/alertmanager/ds-1/api/v2/alerts?active=true&silenced=true&inhibited=true&unprocessed=true"
                + "&filter=cluster%3D%22prod-east%22"
                + "&filter=namespace%3D~%22pay.%2B%7Ccheck%20out%22"
                + "&filter=team%21%3D%22a%26b%3D%5C%22c%5C%22%22")
        // Read-only: no method override, no body.
        #expect(!arguments.contains("-X") && !arguments.contains("-d") && !arguments.contains("--data"))
    }

    @Test func noQueryWithoutAValidScope() async throws {
        let runner = MockRunner(json: "[]")
        let client = gcx(runner)
        // A raw scope cannot reach gcx: `alerts` only takes a `ValidatedScope`, and validation refuses this one.
        #expect(throws: ScopeError.self) { try scope([]).validated(for: AppInfo.dialect) }
        #expect(runner.calls.isEmpty)

        let valid = try scope([Matcher(label: "namespace", value: "payments")]).validated(for: AppInfo.dialect)
        let loaded = try await Loader.load(gcx: client, scope: valid, settings: MapSettings(), now: now)
        #expect(loaded.isEmpty)
        #expect(loaded.scopeKey == valid.key)
        #expect(runner.calls.count == 1)
        #expect(runner.calls[0][2].contains("filter=namespace%3D%22payments%22"))
    }

    @Test func rulesCommandsAreNeverUsed() throws {
        let valid = try scope([Matcher(label: "namespace", value: "payments")]).validated(for: .labels)
        let arguments = AlertCommands.alerts(valid).arguments
        #expect(!arguments.contains("alert") && !arguments.contains("rules"))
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

    @Test func malformedResponseIsAnErrorNotAnEmptyMap() async throws {
        let client = gcx(MockRunner(json: #"{"message":"unauthorized"}"#))
        let valid = try scope([Matcher(label: "namespace", value: "payments")]).validated(for: .labels)
        do {
            _ = try await client.alerts(valid)
            Issue.record("expected an error")
        } catch GCXError.malformed {
        } catch {
            Issue.record("unexpected \(error)")
        }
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

import Foundation

public enum AppInfo {
    public static let name = "Alertmap"
    public static let tagline = "Alerts at a glance"
    /// What the tiles count.
    public static let noun = "alert"
    public static let dialect = ScopeDialect.labels
    public static let matcherHint = "namespace"
    public static let defaultRefresh = 30
}

public struct Legend: Sendable {
    public let low: String
    public let middle: String
    public let high: String
    /// What a gray tile means in this mode.
    public let unknown: String
}

public enum MapMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case severity, state, duration, volume

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .severity: "Severity"
        case .state: "State"
        case .duration: "Duration"
        case .volume: "Volume"
        }
    }

    public func legend(for source: AlertSource) -> Legend {
        if self == .state, source == .pagerDuty {
            return Legend(low: "Resolved", middle: "Acknowledged", high: "Triggered", unknown: "State not reported")
        }
        if source == .pagerDuty {
            if self == .severity { return Legend(low: "Info", middle: "Warning", high: "Critical", unknown: "Unknown severity, or only resolved incidents") }
            if self == .duration { return Legend(low: "New", middle: "Lingering", high: "Long-running", unknown: "No start time, or only resolved incidents") }
        }
        return switch self {
        case .severity: Legend(low: "Info", middle: "Warning", high: "Critical", unknown: "Unknown severity, or only suppressed alerts")
        case .state: Legend(low: "Suppressed", middle: "Unprocessed", high: "Active", unknown: "State not reported")
        case .duration: Legend(low: "New", middle: "Lingering", high: "Long-running", unknown: "No start time, or only suppressed alerts")
        case .volume: Legend(low: "Few", middle: "", high: "Many", unknown: "")
        }
    }

    public func explanation(for source: AlertSource) -> String {
        if source == .pagerDuty {
            return switch self {
            case .severity: "Color is the highest priority among open incidents, or the urgency when there is no priority. Size is the number of incidents."
            case .state: "Color is the incident status: triggered, acknowledged, or resolved. Acknowledged is not resolved. Size is the number of incidents."
            case .duration: "Color is how long the oldest incident has been open. Size is the number of incidents."
            case .volume: "Color and size are both the number of incidents, to show where they concentrate."
            }
        }
        return switch self {
        case .severity: "Color is the highest severity among alerts that are not suppressed. Size is the number of alert instances."
        case .state: "Color is the Alertmanager state: active, unprocessed, or suppressed. Suppressed is not resolved. Size is the number of alert instances."
        case .duration: "Color is how long the oldest unsuppressed alert has been firing. Size is the number of alert instances."
        case .volume: "Color and size are both the number of alert instances, to show where alerts concentrate."
        }
    }

    public var help: String {
        switch self {
        case .severity: "Find where the most severe unsuppressed alerts are."
        case .state: "See which alerts notify, which are silenced or inhibited, and which are not yet routed."
        case .duration: "Find alerts that have been firing for a long time."
        case .volume: "Find alert storms: where alert instances concentrate."
        }
    }
}

public struct MapSettings: Codable, Equatable, Sendable {
    public var mode = MapMode.severity
    /// Labels that form the hierarchy, outermost first. `receiver` is a pseudo-label.
    public var grouping = ["namespace"]
    /// The hierarchy for PagerDuty scopes, which have services rather than namespaces. Nil until changed.
    public var pagerDutyGrouping: [String]?
    /// How far back to include resolved PagerDuty incidents. Nil shows open incidents only.
    public var pagerDutyResolvedMinutes: Int?
    /// The label that names a tile. Alerts sharing it (inside one group) form one tile.
    public var entityLabel = "alertname"
    public var severity = SeverityConfig()
    /// Hours of firing that count as lingering, then long-running.
    public var lingeringHours = 1.0
    public var longRunningHours = 24.0

    public init() {}

    /// These settings with `grouping` set to the hierarchy for a source.
    public func resolved(for source: AlertSource) -> MapSettings {
        var resolved = self
        if source == .pagerDuty {
            resolved.grouping = pagerDutyGrouping ?? ["service"]
        } else {
            resolved.pagerDutyResolvedMinutes = nil
        }
        return resolved
    }

    public mutating func setGrouping(_ labels: [String], for source: AlertSource) {
        if source == .pagerDuty { pagerDutyGrouping = labels } else { grouping = labels }
    }

    /// Changes here need new data. Everything in Alertmap is computed locally from the scoped alerts.
    public var queryKey: String { pagerDutyResolvedMinutes.map { "resolved:\($0)" } ?? "" }
}

/// Everything one scoped refresh returned.
public struct Snapshot: Sendable {
    public let alerts: [Alert]
    public let fetchedAt: Date
    /// The scope the data belongs to. Data is never shown under another key.
    public let scopeKey: String

    public let source: AlertSource

    public init(alerts: [Alert], fetchedAt: Date, scopeKey: String, source: AlertSource = .alertmanager) {
        self.source = source
        self.alerts = alerts
        self.fetchedAt = fetchedAt
        self.scopeKey = scopeKey
    }

    public var isEmpty: Bool { alerts.isEmpty }

    /// Labels worth grouping by: those present on the scoped alerts, most common first.
    public var groupingCandidates: [String] {
        var counts: [String: Int] = [:]
        for alert in alerts { for key in alert.labels.keys { counts[key, default: 0] += 1 } }
        let labels = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
        return labels + (alerts.contains { !$0.receivers.isEmpty } ? ["receiver"] : [])
    }

    /// Things the reader must know to not misread the map.
    public func notes(_ settings: MapSettings) -> [String] {
        let unknown = alerts.filter { settings.severity.tier($0) == nil }.count
        var notes: [String] = []
        if unknown > 0 {
            notes.append("\(Format.count(unknown, source.noun)) without a recognized \(settings.severity.label) label. Shown as unknown, not as fine.")
        }
        return notes
    }
}

public enum Loader {
    public static func load(
        client: Alertmanager, pagerDuty: PagerDuty = PagerDuty(), scope: ValidatedScope, settings: MapSettings, now: Date = Date()
    ) async throws -> Snapshot {
        let alerts =
            switch scope.scope.source {
            case .alertmanager: try await client.alerts(scope)
            case .pagerDuty:
                try await pagerDuty.alerts(scope, resolvedSince: settings.pagerDutyResolvedMinutes.map { now.addingTimeInterval(-Double($0) * 60) }, now: now)
            }
        return Snapshot(alerts: alerts, fetchedAt: now, scopeKey: scope.key, source: scope.scope.source)
    }
}

/// Alerts that share a tile.
public struct AlertGroup: Sendable {
    public let id: String
    public let name: String
    /// The grouping labels and their values, outermost first.
    public let path: [(label: String, value: String)]
    public let alerts: [Alert]
}

public enum TreeBuilder {
    static let separator = "\u{1F}"

    static func entityID(_ alert: Alert, _ settings: MapSettings) -> String {
        (settings.grouping + [settings.entityLabel]).map { "\($0)=\(alert.value($0))" }.joined(separator: separator)
    }

    public static func build(_ snapshot: Snapshot, settings: MapSettings, name: String) -> TreeNode {
        let groups = Dictionary(grouping: snapshot.alerts) { entityID($0, settings) }
        let largest = Double(groups.values.map(\.count).max() ?? 0)

        func leaf(_ id: String, _ alerts: [Alert]) -> TreeNode {
            let score = score(alerts, settings, largest: largest, now: snapshot.fetchedAt)
            let label = alerts[0].value(settings.entityLabel)
            return TreeNode(
                id: id, name: label.isEmpty ? "(no \(settings.entityLabel))" : label, kind: "\(snapshot.source.noun.capitalized) group",
                size: Score.tileSize(Double(alerts.count), largest: largest), score: score.value,
                entityID: id, detail: "\(Format.count(alerts.count, snapshot.source.noun)) · \(score.text)", count: alerts.count,
                warningCount: Score.isMiddle(score.value) ? 1 : 0, criticalCount: Score.isTop(score.value) ? 1 : 0)
        }

        func level(_ alerts: [Alert], depth: Int, prefix: String) -> [TreeNode] {
            guard depth < settings.grouping.count else {
                return Dictionary(grouping: alerts) { entityID($0, settings) }.map { leaf($0.key, $0.value) }
            }
            let label = settings.grouping[depth]
            return Dictionary(grouping: alerts) { $0.value(label) }.map { value, members in
                let id = prefix + "\(label)=\(value)" + separator
                return TreeNode.group(
                    id: "group:" + id, name: value.isEmpty ? "(no \(label))" : value, kind: label.capitalized,
                    children: level(members, depth: depth + 1, prefix: id), noun: snapshot.source.noun)
            }
        }
        let root = TreeNode.group(id: "root", name: name, kind: "Scope", children: level(snapshot.alerts, depth: 0, prefix: ""), noun: snapshot.source.noun)
        return root
    }

    public static func entity(_ id: String, in snapshot: Snapshot, settings: MapSettings) -> AlertGroup? {
        let alerts = snapshot.alerts.filter { entityID($0, settings) == id }
        guard let first = alerts.first else { return nil }
        return AlertGroup(
            id: id, name: first.value(settings.entityLabel),
            path: settings.grouping.map { ($0, first.value($0)) },
            alerts: alerts.sorted { ($0.startsAt ?? .distantFuture) < ($1.startsAt ?? .distantFuture) })
    }

    /// The color score of one tile and the words that go with it.
    public static func score(_ alerts: [Alert], _ settings: MapSettings, largest: Double, now: Date) -> (value: Double?, text: String) {
        let live = alerts.filter { !$0.isSuppressed && $0.state != .resolved }
        let quiet = alerts.contains(where: \.isSuppressed) ? "suppressed" : "resolved"
        switch settings.mode {
        case .severity:
            guard !live.isEmpty else { return (nil, quiet) }
            guard let top = live.compactMap(settings.severity.tier).max() else { return (nil, "unknown severity") }
            return (top.score, top.title.lowercased())
        case .state:
            if alerts.contains(where: { $0.state == .active }) { return (1, "active") }
            if alerts.contains(where: { $0.state == .acknowledged }) { return (0.5, "acknowledged") }
            if alerts.contains(where: { $0.state == .unprocessed }) { return (0.5, "unprocessed") }
            if alerts.contains(where: \.isSuppressed) { return (0, "suppressed") }
            if alerts.contains(where: { $0.state == .resolved }) { return (0, "resolved") }
            return (nil, "unknown state")
        case .duration:
            guard !live.isEmpty else { return (nil, quiet) }
            guard let oldest = live.compactMap(\.startsAt).min() else { return (nil, "no start time") }
            let age = now.timeIntervalSince(oldest)
            return (Score.scaled(age / 3600, middle: settings.lingeringHours, top: settings.longRunningHours), "firing for \(Format.age(age))")
        case .volume:
            return (Score.relative(Double(alerts.count), largest: largest), Format.count(alerts.count, "instance"))
        }
    }
}

/// Synthetic alerts for `--demo`, screenshots, and tests. No backend involved.
public enum Demo {
    public static let scope = Scope(
        name: "Demo",
        matchers: [Matcher(label: "cluster", value: "demo")])

    public static func snapshot(settings: MapSettings = MapSettings(), now: Date = Date()) -> Snapshot {
        var alerts: [Alert] = []
        func add(_ name: String, _ namespace: String, _ severity: String?, count: Int, hours: Double, state: Alert.State = .active) {
            for index in 0..<count {
                var labels = ["alertname": name, "namespace": namespace, "cluster": "demo", "pod": "\(namespace)-\(index)"]
                labels["severity"] = severity
                alerts.append(
                    Alert(
                        fingerprint: "\(name)-\(namespace)-\(index)", labels: labels,
                        annotations: ["summary": "\(name) on \(namespace)-\(index)", "runbook_url": "https://example.com/runbooks/\(name)"],
                        startsAt: now.addingTimeInterval(-hours * 3600 - Double(index) * 240),
                        generatorURL: "https://example.com/graph?g0.expr=up", receivers: ["team-\(namespace)"], state: state,
                        silencedBy: state == .suppressed ? ["4f6c1c7e"] : []))
            }
        }
        add("KubePodCrashLooping", "payments", "critical", count: 9, hours: 0.4)
        add("HighErrorRate", "payments", "critical", count: 2, hours: 2)
        add("KubeDeploymentReplicasMismatch", "payments", "warning", count: 4, hours: 5)
        add("TargetDown", "checkout", "warning", count: 14, hours: 0.2)
        add("HighLatency", "checkout", "warning", count: 3, hours: 30)
        add("CPUThrottlingHigh", "checkout", "info", count: 11, hours: 70)
        add("KubeJobFailed", "batch", "warning", count: 6, hours: 12, state: .suppressed)
        add("DiskWillFillIn4Hours", "batch", "critical", count: 1, hours: 1)
        add("Watchdog", "monitoring", "none", count: 1, hours: 400)
        add("CustomHeartbeat", "monitoring", nil, count: 3, hours: 3)
        add("NodeClockSkew", "kube-system", "warning", count: 2, hours: 8, state: .unprocessed)
        return Snapshot(alerts: alerts, fetchedAt: now, scopeKey: scope.key)
    }
}

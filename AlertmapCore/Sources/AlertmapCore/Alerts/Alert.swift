import Foundation

/// One alert instance as Alertmanager reports it. Not an alert rule.
public struct Alert: Decodable, Sendable, Hashable, Identifiable {
    public enum State: String, Sendable, Hashable {
        /// Firing and notifying.
        case active
        /// Firing, but silenced, inhibited, or muted. Not resolved.
        case suppressed
        /// Received, not yet routed.
        case unprocessed
        case unknown

        public var title: String {
            switch self {
            case .active: "Active"
            case .suppressed: "Suppressed"
            case .unprocessed: "Unprocessed"
            case .unknown: "Unknown state"
            }
        }
    }

    public let fingerprint: String
    public let labels: [String: String]
    public let annotations: [String: String]
    public let startsAt: Date?
    public let endsAt: Date?
    public let updatedAt: Date?
    public let generatorURL: String?
    public let receivers: [String]
    public let state: State
    public let silencedBy: [String]
    public let inhibitedBy: [String]
    public let mutedBy: [String]

    public var id: String { fingerprint }
    public var name: String { labels["alertname"] ?? "(no alertname)" }
    public var isSuppressed: Bool { state == .suppressed }

    /// A label value, with `receiver` as a pseudo-label for the notification receivers.
    public func value(_ label: String) -> String {
        label == "receiver" ? receivers.sorted().joined(separator: ", ") : (labels[label] ?? "")
    }

    public init(
        fingerprint: String, labels: [String: String], annotations: [String: String] = [:], startsAt: Date? = nil,
        endsAt: Date? = nil, updatedAt: Date? = nil, generatorURL: String? = nil, receivers: [String] = [],
        state: State = .active, silencedBy: [String] = [], inhibitedBy: [String] = [], mutedBy: [String] = []
    ) {
        self.fingerprint = fingerprint
        self.labels = labels
        self.annotations = annotations
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.updatedAt = updatedAt
        self.generatorURL = generatorURL
        self.receivers = receivers
        self.state = state
        self.silencedBy = silencedBy
        self.inhibitedBy = inhibitedBy
        self.mutedBy = mutedBy
    }

    enum CodingKeys: String, CodingKey {
        case fingerprint, labels, annotations, startsAt, endsAt, updatedAt, generatorURL, receivers, status
    }

    private struct Receiver: Decodable { var name: String? }
    private struct Status: Decodable {
        var state: String?
        var silencedBy: [String]?
        var inhibitedBy: [String]?
        var mutedBy: [String]?
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        labels = try container.decode([String: String].self, forKey: .labels)
        annotations = try container.decodeIfPresent([String: String].self, forKey: .annotations) ?? [:]
        startsAt = Self.date(try container.decodeIfPresent(String.self, forKey: .startsAt))
        endsAt = Self.date(try container.decodeIfPresent(String.self, forKey: .endsAt))
        updatedAt = Self.date(try container.decodeIfPresent(String.self, forKey: .updatedAt))
        let url = try container.decodeIfPresent(String.self, forKey: .generatorURL)
        generatorURL = (url ?? "").isEmpty ? nil : url
        receivers = (try container.decodeIfPresent([Receiver].self, forKey: .receivers) ?? []).compactMap(\.name)
        let status = try container.decodeIfPresent(Status.self, forKey: .status)
        state = State(rawValue: status?.state ?? "") ?? .unknown
        silencedBy = status?.silencedBy ?? []
        inhibitedBy = status?.inhibitedBy ?? []
        mutedBy = status?.mutedBy ?? []
        // Old Alertmanagers omit the fingerprint. The label set identifies an alert just as well.
        fingerprint =
            try container.decodeIfPresent(String.self, forKey: .fingerprint)
            ?? labels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    }

    /// RFC 3339 with any number of fractional digits. Alertmanager uses a year-1 date for "not set".
    static func date(_ text: String?) -> Date? {
        guard var text, !text.isEmpty else { return nil }
        if let fraction = text.range(of: "\\.\\d+", options: .regularExpression) { text.removeSubrange(fraction) }
        guard let date = ISO8601DateFormatter().date(from: text), date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }
}

/// Which label carries severity and which of its values mean what. Matching ignores case.
public struct SeverityConfig: Codable, Equatable, Sendable {
    public enum Tier: Int, Comparable, Sendable, CaseIterable {
        case info, warning, critical

        public static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rawValue < rhs.rawValue }

        public var score: Double { [0, 0.5, 1][rawValue] }
        public var title: String { ["Info", "Warning", "Critical"][rawValue] }
    }

    public var label = "severity"
    public var critical = ["critical", "crit", "page", "fatal", "emergency", "p1", "sev1"]
    public var warning = ["warning", "warn", "error", "high", "major", "p2", "sev2"]
    public var info = ["info", "informational", "notice", "low", "minor", "none", "p3", "p4", "sev3"]

    public init() {}

    /// Nil when the alert has no severity label or an unlisted value. Unknown is not "fine".
    public func tier(_ alert: Alert) -> Tier? {
        guard let value = alert.labels[label]?.lowercased(), !value.isEmpty else { return nil }
        if critical.contains(where: { $0.lowercased() == value }) { return .critical }
        if warning.contains(where: { $0.lowercased() == value }) { return .warning }
        if info.contains(where: { $0.lowercased() == value }) { return .info }
        return nil
    }
}

public enum AlertCommands {
    /// Scoped alert instances from one Alertmanager, through Grafana's authenticated proxy.
    /// Every scope matcher becomes a `filter` parameter, so Alertmanager does the filtering.
    public static func alerts(_ scope: ValidatedScope) -> GCXInvocation {
        var unreserved = CharacterSet.alphanumerics
        unreserved.insert(charactersIn: "-._~")
        func encode(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }

        var query = ["active=true", "silenced=true", "inhibited=true", "unprocessed=true"]
        query += scope.labelMatchers.map { "filter=" + encode($0) }
        let path = "/api/alertmanager/\(encode(scope.scope.datasourceUID))/api/v2/alerts?" + query.joined(separator: "&")
        return GCXInvocation(
            ["api", path, "--context", scope.scope.context, "-o", "json"],
            summary: "api /api/alertmanager/<uid>/api/v2/alerts (\(scope.scope.matchers.count) filters)")
    }
}

extension GCX {
    public func alerts(_ scope: ValidatedScope) async throws -> [Alert] {
        try Self.decode([Alert].self, from: try await run(AlertCommands.alerts(scope)))
    }
}

import Foundation

public enum MatchOperator: String, Codable, CaseIterable, Sendable, Identifiable {
    case equal = "="
    case notEqual = "!="
    case regex = "=~"
    case notRegex = "!~"

    public var id: String { rawValue }
    var isPositive: Bool { self == .equal || self == .regex }
}

public struct Matcher: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var label: String
    public var op: MatchOperator
    public var value: String

    public init(id: UUID = UUID(), label: String, op: MatchOperator = .equal, value: String) {
        self.id = id
        self.label = label
        self.op = op
        self.value = value
    }

    enum CodingKeys: String, CodingKey { case label, op = "operator", value }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = UUID()
        label = try container.decode(String.self, forKey: .label)
        op = try container.decode(MatchOperator.self, forKey: .op)
        value = try container.decode(String.self, forKey: .value)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(op, forKey: .op)
        try container.encode(value, forKey: .value)
    }
}

/// How a backend spells label names and matchers.
public enum ScopeDialect: Sendable {
    /// Prometheus-style selectors: Alertmanager filters and Loki stream selectors.
    case labels
    /// TraceQL attributes such as `resource.k8s.namespace.name`.
    case traceQL
    /// The fields in `PagerDutyField`, equality only.
    case pagerDuty
}

/// Where a scope's alerts come from.
public enum AlertSource: String, Codable, CaseIterable, Sendable, Identifiable {
    case alertmanager
    case pagerDuty = "pagerduty"

    public var id: String { rawValue }
    public var title: String { self == .alertmanager ? "Alertmanager" : "PagerDuty" }
    /// What the tiles count.
    public var noun: String { self == .alertmanager ? AppInfo.noun : "incident" }
}

/// A named, reusable restriction: where the alerts come from, and which subset of them.
public struct Scope: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    /// Where Alertmanager listens, normally the local end of a port-forward.
    public var host: String
    public var port: Int
    public var matchers: [Matcher]
    /// `host` and `port` only apply to Alertmanager. PagerDuty has one fixed address.
    public var source: AlertSource

    public static let defaultHost = "localhost"
    public static let defaultPort = 9093

    public init(
        id: UUID = UUID(), name: String = "", host: String = Scope.defaultHost, port: Int = Scope.defaultPort,
        source: AlertSource = .alertmanager, matchers: [Matcher] = []
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.source = source
        self.matchers = matchers
    }

    enum CodingKeys: String, CodingKey { case id, name, host, port, source, matchers }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        // Scopes saved before 0.2.0 have no address. They keep their matchers and get the default one.
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? Self.defaultHost
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? Self.defaultPort
        source = try container.decodeIfPresent(AlertSource.self, forKey: .source) ?? .alertmanager
        matchers = try container.decode([Matcher].self, forKey: .matchers)
    }

    /// `host:port`, with an IPv6 host in brackets.
    public var address: String {
        if source == .pagerDuty { return PagerDuty.host }
        return host.contains(":") && !host.hasPrefix("[") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// Identifies the data a scope selects. Cached data is only reused under the same key.
    public var key: String {
        let rendered = matchers.map { "\($0.label)\($0.op.rawValue)\($0.value)" }.sorted().joined(separator: "\u{1F}")
        return [address, rendered].joined(separator: "\u{1E}")
    }

    /// One line for the toolbar and tooltips, such as `cluster="prod", namespace="payments"`.
    public var summary: String {
        matchers.map { "\($0.label)\($0.op.rawValue)\"\($0.value)\"" }.joined(separator: ", ")
    }

    /// The only way to get a scope that queries accept.
    public func validated(for dialect: ScopeDialect) throws -> ValidatedScope {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { throw ScopeError.missingName }
        if source == .pagerDuty { return try validatedForPagerDuty() }
        if host.isEmpty { throw ScopeError.missingHost }
        // A host name, an IPv4 address, or an IPv6 address. No scheme, port, or path.
        guard host.range(of: "^([A-Za-z0-9_.-]+|\\[[0-9A-Fa-f:.]+\\]|[0-9A-Fa-f]*:[0-9A-Fa-f]*:[0-9A-Fa-f:.]*)$", options: .regularExpression) != nil else {
            throw ScopeError.invalidHost(host)
        }
        guard (1...65535).contains(port) else { throw ScopeError.invalidPort }
        if matchers.isEmpty { throw ScopeError.noMatchers }

        let labelPattern =
            switch dialect {
            case .labels: "^[A-Za-z_][A-Za-z0-9_]*$"
            case .traceQL: "^(resource|span)\\.[A-Za-z_][A-Za-z0-9_.-]*$"
            case .pagerDuty: "^(service_id|team_id|urgency)$"
            }
        for matcher in matchers {
            guard matcher.label.range(of: labelPattern, options: .regularExpression) != nil else {
                throw ScopeError.invalidLabel(matcher.label)
            }
            if matcher.value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                throw ScopeError.invalidValue(label: matcher.label)
            }
            if matcher.op == .regex || matcher.op == .notRegex {
                guard (try? NSRegularExpression(pattern: matcher.value)) != nil else {
                    throw ScopeError.invalidRegex(label: matcher.label)
                }
            }
        }
        // At least one matcher must actually narrow the data. `x!="a"` or `x=~".*"` alone still match everything.
        guard matchers.contains(where: Self.restricts) else { throw ScopeError.unrestricted }
        return ValidatedScope(scope: self, dialect: dialect)
    }

    /// Matchers on the same field widen the selection, matchers on different fields narrow it.
    private func validatedForPagerDuty() throws -> ValidatedScope {
        if matchers.isEmpty { throw ScopeError.noMatchers }
        for matcher in matchers {
            guard let field = PagerDutyField(rawValue: matcher.label) else { throw ScopeError.invalidLabel(matcher.label) }
            guard matcher.op == .equal else { throw ScopeError.unsupportedOperator(label: matcher.label) }
            let pattern = field == .urgency ? "^(high|low)$" : "^[A-Za-z0-9]+$"
            guard matcher.value.range(of: pattern, options: .regularExpression) != nil else {
                throw ScopeError.invalidValue(label: matcher.label)
            }
        }
        // Urgency alone would select the whole account.
        guard matchers.contains(where: { $0.label != PagerDutyField.urgency.rawValue }) else { throw ScopeError.unrestricted }
        return ValidatedScope(scope: self, dialect: .pagerDuty)
    }

    static func restricts(_ matcher: Matcher) -> Bool {
        switch matcher.op {
        case .equal:
            return !matcher.value.isEmpty
        case .regex:
            // A regex that accepts the empty string also accepts series without the label.
            guard let regex = try? NSRegularExpression(pattern: "^(?:\(matcher.value))$") else { return false }
            if regex.firstMatch(in: "", range: NSRange(location: 0, length: 0)) != nil { return false }
            // `.+` and friends match every value.
            let wildcards = CharacterSet(charactersIn: ".+*?()|^$")
            return !matcher.value.unicodeScalars.allSatisfy(wildcards.contains)
        case .notEqual, .notRegex:
            return false
        }
    }
}

public enum ScopeError: Error, Equatable, LocalizedError {
    case missingName, missingHost, invalidPort, noMatchers, unrestricted
    case invalidHost(String)
    case invalidLabel(String)
    case invalidValue(label: String)
    case invalidRegex(label: String)
    case unsupportedOperator(label: String)

    public var errorDescription: String? {
        switch self {
        case .missingName: "Give the scope a name."
        case .missingHost: "Enter the Alertmanager host."
        case .invalidPort: "Enter a port from 1 to 65535."
        case .noMatchers: "Add at least one matcher. A scope without matchers would query everything."
        case .unrestricted:
            "Add a matcher that narrows the data, such as namespace = payments, or service_id for PagerDuty. Negative, match-all, or urgency matchers alone are too broad."
        case .invalidHost(let host): "\"\(host)\" is not a host name or IP address. Leave out http:// and the port."
        case .invalidLabel(let label): "\"\(label)\" is not a valid name for this backend."
        case .invalidValue(let label): "The value for \(label) is not allowed."
        case .unsupportedOperator(let label): "PagerDuty only supports = for \(label)."
        case .invalidRegex(let label): "The value for \(label) is not a valid regular expression."
        }
    }
}

/// Proof that a scope passed validation. Telemetry queries take this type, never a raw `Scope`.
public struct ValidatedScope: Sendable, Hashable {
    public let scope: Scope
    public let dialect: ScopeDialect

    init(scope: Scope, dialect: ScopeDialect) {
        self.scope = scope
        self.dialect = dialect
    }

    public var key: String { scope.key }

    /// `label="value"` terms for a Loki selector or Alertmanager filters. Every matcher is rendered.
    public var labelMatchers: [String] {
        scope.matchers.map { "\($0.label)\($0.op.rawValue)\(Self.quote($0.value))" }
    }

    /// `resource.x = "value"` terms for a TraceQL spanset filter. Every matcher is rendered.
    public var traceQLConditions: [String] {
        scope.matchers.map { "\($0.label) \($0.op.rawValue) \(Self.quote($0.value))" }
    }

    /// A double-quoted string literal. Backslashes and quotes cannot break out of it.
    public static func quote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// Scopes live in one small JSON file owned by the app. The layout is the same in Alertmap, Logmap, and Tracemap.
public enum ScopeFileError: LocalizedError, Equatable {
    case unreadable
    case unsupportedVersion(Int)
    case duplicateID
    case invalidScope(name: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .unreadable: "This is not a scopes file. A field is missing or has the wrong type."
        case .unsupportedVersion(let version): "Scopes file version \(version) is not supported. Use version 1."
        case .duplicateID: "Two scopes share the same id."
        case .invalidScope(let name, let reason): "Scope \"\(name)\" cannot be imported. \(reason)"
        }
    }
}

public struct ScopeStore: Sendable {
    struct File: Codable {
        var version = 1
        var scopes: [Scope]
    }

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public init(appName: String) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        url = base.appendingPathComponent(appName).appendingPathComponent("scopes.json")
    }

    public func load() -> [Scope] {
        guard let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        return file.scopes
    }

    public func save(_ scopes: [Scope]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encode(scopes).write(to: url, options: .atomic)
    }

    /// The saved file and an exported file are the same format.
    public func encode(_ scopes: [Scope]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(File(scopes: scopes))
    }

    /// Reads an import file. One bad scope refuses the whole file, so nothing unusable or unrestricted gets in.
    public func decode(_ data: Data, dialect: ScopeDialect) throws -> [Scope] {
        let file: File
        do {
            file = try JSONDecoder().decode(File.self, from: data)
        } catch {
            throw ScopeFileError.unreadable
        }
        guard file.version == 1 else { throw ScopeFileError.unsupportedVersion(file.version) }
        guard Set(file.scopes.map(\.id)).count == file.scopes.count else { throw ScopeFileError.duplicateID }
        for scope in file.scopes {
            do {
                _ = try scope.validated(for: dialect)
            } catch {
                throw ScopeFileError.invalidScope(name: scope.name, reason: error.localizedDescription)
            }
        }
        return file.scopes
    }

    /// Replaces every saved scope with the file's scopes, keeping a backup of the old file beside it.
    public func replace(with data: Data, dialect: ScopeDialect) throws -> [Scope] {
        let scopes = try decode(data, dialect: dialect)
        if FileManager.default.fileExists(atPath: url.path) {
            let backup = url.deletingLastPathComponent().appendingPathComponent("scopes-backup-\(UUID().uuidString).json")
            try FileManager.default.copyItem(at: url, to: backup)
        }
        try save(scopes)
        return scopes
    }
}

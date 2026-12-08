import Foundation

public enum PagerDutyError: Error, Equatable, Sendable {
    case missingKey
    case unreachable(detail: String)
    case timedOut
    case unauthorized(status: Int)
    case rateLimited
    case rejected(status: Int, detail: String)
    case tooMany(limit: Int)
    case malformed(String)
}

extension PagerDutyError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingKey: "Add a PagerDuty API key"
        case .unreachable: "Could not reach PagerDuty"
        case .timedOut: "PagerDuty timed out"
        case .unauthorized: "PagerDuty refused the API key"
        case .rateLimited: "PagerDuty rate limit exceeded"
        case .rejected(let status, _): "PagerDuty answered with HTTP \(status)"
        case .tooMany: "Too many incidents"
        case .malformed: "The response is not from PagerDuty"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .missingKey: "Enter a read-only REST API key in Settings → Scopes, on a PagerDuty scope."
        case .unreachable(let detail): "Check the network connection. \(detail)"
        case .timedOut: "Try again, or narrow the scope."
        case .unauthorized(let status): "HTTP \(status). Check the API key in Settings → Scopes."
        case .rateLimited: "Wait a minute, or refresh less often."
        case .rejected(_, let detail), .malformed(let detail): detail
        case .tooMany(let limit): "More than \(limit) incidents match. Narrow the scope, or shorten the resolved window."
        }
    }
}

/// Reads open, and optionally recently resolved, incidents from the PagerDuty REST API v2. Only ever sends GET.
public struct PagerDuty: Sendable {
    public static let host = "api.pagerduty.com"
    static let pageSize = 100
    /// The API refuses requests where offset + limit goes past this.
    static let maxIncidents = 10_000
    /// How long before the resolved window an incident may have opened and still be found. Searching all history times out.
    static let resolvedLookback: TimeInterval = 30 * 24 * 3600

    private let transport: HTTPTransport
    private let apiKey: @Sendable () -> String?
    private let timeout: TimeInterval
    private let maxBytes: Int

    public init(
        transport: HTTPTransport = URLSessionTransport(), apiKey: @escaping @Sendable () -> String? = { APIKeyStore.pagerDuty.load() },
        timeout: TimeInterval = 30, maxBytes: Int = 48 << 20
    ) {
        self.transport = transport
        self.apiKey = apiKey
        self.timeout = timeout
        self.maxBytes = maxBytes
    }

    /// Every scope matcher becomes a query parameter, so PagerDuty does the filtering.
    static func incidentsURL(_ scope: ValidatedScope, offset: Int, resolvedSince: Date? = nil, now: Date = Date()) -> URL {
        var components = URLComponents(string: "https://\(host)/incidents")!
        var query = (resolvedSince != nil ? ["resolved"] : ["triggered", "acknowledged"]).map { URLQueryItem(name: "statuses[]", value: $0) }
        query += [URLQueryItem(name: "limit", value: String(pageSize)), URLQueryItem(name: "offset", value: String(offset))]
        if let resolvedSince {
            let date = ISO8601DateFormatter()
            // Newest first, so reading can stop at the cutoff. `since` is not documented to filter on the resolution time.
            query += [
                URLQueryItem(name: "sort_by", value: "resolved_at:desc"),
                URLQueryItem(name: "since", value: date.string(from: resolvedSince.addingTimeInterval(-resolvedLookback))),
                URLQueryItem(name: "until", value: date.string(from: now)),
            ]
        } else {
            // Keeps incidents opened more than a month ago, which the default window drops.
            query.append(URLQueryItem(name: "date_range", value: "all"))
        }
        for matcher in scope.scope.matchers {
            guard let field = PagerDutyField(rawValue: matcher.label) else { continue }
            query.append(URLQueryItem(name: field.parameter, value: matcher.value))
        }
        components.queryItems = query
        return components.url!
    }

    /// Open incidents of any age, plus those resolved at or after `resolvedSince` when it is set,
    /// if they opened within `resolvedLookback` before it.
    public func alerts(_ scope: ValidatedScope, resolvedSince: Date? = nil, now: Date = Date()) async throws -> [Alert] {
        // A scope validated for another backend carries matchers PagerDuty would not apply.
        precondition(scope.dialect == .pagerDuty)
        guard let key = apiKey(), !key.isEmpty else { throw PagerDutyError.missingKey }
        let headers = ["Authorization": "Token token=\(key)", "Accept": "application/vnd.pagerduty+json;version=2"]
        let open = try await incidents(scope, headers: headers)
        let resolved = if let resolvedSince { try await incidents(scope, headers: headers, resolvedSince: resolvedSince, now: now) } else { [Incident]() }
        // An incident can move between pages, or be resolved between the two reads. The resolved copy is newer.
        var seen = Set(resolved.map(\.id))
        let stillOpen = open.filter { seen.insert($0.id).inserted }
        seen = []
        return (stillOpen + resolved.filter { seen.insert($0.id).inserted }).map(\.alert)
    }

    private func incidents(_ scope: ValidatedScope, headers: [String: String], resolvedSince: Date? = nil, now: Date = Date()) async throws -> [Incident] {
        var incidents: [Incident] = []
        var offset = 0
        while true {
            let page = try await page(Self.incidentsURL(scope, offset: offset, resolvedSince: resolvedSince, now: now), headers: headers)
            if let resolvedSince {
                for incident in page.incidents {
                    guard let resolvedAt = Alert.date(incident.resolved_at) else {
                        throw PagerDutyError.malformed("Resolved incident \(incident.id) has no resolution time.")
                    }
                    guard resolvedAt >= resolvedSince else { return incidents }
                    incidents.append(incident)
                }
            } else {
                incidents += page.incidents
            }
            guard page.more else { return incidents }
            offset += Self.pageSize
            // A truncated map would look calmer than reality, so refuse instead.
            guard offset < Self.maxIncidents else { throw PagerDutyError.tooMany(limit: Self.maxIncidents) }
        }
    }

    private struct Page: Decodable {
        var incidents: [Incident]
        var more: Bool
    }

    private func page(_ url: URL, headers: [String: String]) async throws -> Page {
        let data: Data
        let status: Int
        do {
            (data, status) = try await transport.get(url, headers: headers, timeout: timeout)
        } catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .timedOut: throw PagerDutyError.timedOut
            default: throw PagerDutyError.unreachable(detail: error.localizedDescription)
            }
        }
        guard data.count <= maxBytes else { throw PagerDutyError.rejected(status: status, detail: "The response is too large.") }
        let preview = String(decoding: data.prefix(200), as: UTF8.self)
        switch status {
        case 200..<300: break
        case 401, 403: throw PagerDutyError.unauthorized(status: status)
        case 429: throw PagerDutyError.rateLimited
        default: throw PagerDutyError.rejected(status: status, detail: preview)
        }
        do {
            return try JSONDecoder().decode(Page.self, from: data)
        } catch {
            throw PagerDutyError.malformed("Expected a list of incidents. It starts with: \(preview)")
        }
    }
}

/// The only things a PagerDuty scope can match on: what the API filters by itself.
public enum PagerDutyField: String, CaseIterable, Identifiable, Sendable {
    case serviceID = "service_id"
    case teamID = "team_id"
    case urgency

    public var id: String { rawValue }

    var parameter: String {
        switch self {
        case .serviceID: "service_ids[]"
        case .teamID: "team_ids[]"
        case .urgency: "urgencies[]"
        }
    }
}

/// An incident, as much of it as the map uses.
struct Incident: Decodable {
    struct Reference: Decodable {
        var summary: String?
    }

    var id: String
    var title: String
    var status: String
    var urgency: String?
    var incident_number: Int?
    var created_at: String?
    var updated_at: String?
    var resolved_at: String?
    var html_url: String?
    var priority: Reference?
    var service: Reference?
    var escalation_policy: Reference?
    var teams: [Reference]?

    var alert: Alert {
        var labels = ["alertname": title]
        labels["service"] = service?.summary
        labels["team"] = teams?.compactMap(\.summary).sorted().first
        labels["escalation_policy"] = escalation_policy?.summary
        labels["urgency"] = urgency
        labels["priority"] = priority?.summary
        // Priority is the better signal. Accounts without priorities still have urgency.
        labels["severity"] = priority?.summary ?? urgency.map { $0 == "high" ? "critical" : "info" }
        var annotations: [String: String] = [:]
        if let incident_number { annotations["incident"] = "#\(incident_number)" }
        let state: Alert.State =
            switch status {
            case "triggered": .active
            case "acknowledged": .acknowledged
            case "resolved": .resolved
            default: .unknown
            }
        return Alert(
            fingerprint: id, labels: labels, annotations: annotations, startsAt: Alert.date(created_at),
            endsAt: state == .resolved ? Alert.date(resolved_at) : nil,
            updatedAt: Alert.date(updated_at), generatorURL: html_url, state: state)
    }
}

import Foundation

/// A stand-in for api.pagerduty.com, for `--mock-pagerduty` and tests. Nothing leaves the machine.
/// It applies the same filters and paging as `GET /incidents`, so the real client runs unchanged.
public struct MockPagerDuty: HTTPTransport {
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    public static let scopes = [
        Scope(
            name: "Mock: Shop team", source: .pagerDuty,
            matchers: [Matcher(label: "team_id", value: "PTEAMSHOP")]),
        Scope(
            name: "Mock: Batch service", source: .pagerDuty,
            matchers: [Matcher(label: "service_id", value: "PBATCH")]),
    ]

    private struct Service {
        let id: String, name: String, teamID: String, team: String
    }

    private static let payments = Service(id: "PPAYMENTS", name: "Payments API", teamID: "PTEAMSHOP", team: "Shop")
    private static let checkout = Service(id: "PCHECKOUT", name: "Checkout", teamID: "PTEAMSHOP", team: "Shop")
    private static let batch = Service(id: "PBATCH", name: "Batch Jobs", teamID: "PTEAMDATA", team: "Data")

    private struct Row {
        let title: String, service: Service, urgency: String, priority: String?, status: String
        let count: Int, hours: Double
        var resolvedHours: Double? = nil
    }

    private static let rows = [
        Row(title: "Payment authorizations failing", service: payments, urgency: "high", priority: "P1", status: "triggered", count: 3, hours: 0.5),
        Row(title: "Elevated 5xx rate", service: payments, urgency: "high", priority: "P2", status: "acknowledged", count: 2, hours: 3),
        Row(title: "Certificate expires soon", service: payments, urgency: "low", priority: nil, status: "triggered", count: 1, hours: 900),
        Row(title: "Cart latency above SLO", service: checkout, urgency: "high", priority: nil, status: "triggered", count: 7, hours: 1.5),
        Row(title: "Synthetic checkout failed", service: checkout, urgency: "low", priority: "P4", status: "acknowledged", count: 4, hours: 26),
        Row(title: "Nightly export did not finish", service: batch, urgency: "low", priority: "P3", status: "triggered", count: 2, hours: 9),
        Row(title: "Ledger disk pressure", service: payments, urgency: "high", priority: "P1", status: "resolved", count: 2, hours: 5, resolvedHours: 2),
        Row(title: "Certificate rotation overdue", service: checkout, urgency: "low", priority: nil, status: "resolved", count: 1, hours: 500, resolvedHours: 3),
        Row(title: "Retired host still paging", service: checkout, urgency: "low", priority: nil, status: "resolved", count: 1, hours: 2000, resolvedHours: 1),
        Row(title: "Export queue backlog", service: batch, urgency: "low", priority: "P3", status: "resolved", count: 1, hours: 100, resolvedHours: 72),
    ]

    private func incidents() -> [(service: Service, urgency: String, status: String, json: [String: Any])] {
        let date = ISO8601DateFormatter()
        var number = 1000
        return Self.rows.flatMap { row in
            (0..<row.count).map { index in
                number += 1
                let id = "QMOCK\(number)"
                var json: [String: Any] = [
                    "id": id, "type": "incident", "incident_number": number, "title": row.title, "status": row.status,
                    "urgency": row.urgency,
                    "created_at": date.string(from: now().addingTimeInterval(-row.hours * 3600 - Double(index) * 240)),
                    "html_url": "https://example.com/incidents/\(id)",
                    "service": ["id": row.service.id, "summary": row.service.name],
                    "teams": [["id": row.service.teamID, "summary": row.service.team]],
                    "escalation_policy": ["summary": "\(row.service.team) on-call"],
                ]
                json["resolved_at"] = row.resolvedHours.map { date.string(from: now().addingTimeInterval(-$0 * 3600 - Double(index) * 240)) }
                json["priority"] = row.priority.map { ["summary": $0] }
                return (row.service, row.urgency, row.status, json)
            }
        }
    }

    public func get(_ url: URL, headers: [String: String], timeout: TimeInterval) async throws -> (Data, status: Int) {
        func body(_ object: [String: Any], _ status: Int) throws -> (Data, status: Int) {
            (try JSONSerialization.data(withJSONObject: object), status)
        }
        guard headers["Authorization"]?.hasPrefix("Token token=") == true else {
            return try body(["error": ["message": "Unauthorized", "code": 2006]], 401)
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard url.path == "/incidents" else { return try body(["error": ["message": "Not Found", "code": 2100]], 404) }
        func values(_ name: String) -> [String] { items.filter { $0.name == name }.compactMap(\.value) }
        func allows(_ name: String, _ value: String) -> Bool {
            let wanted = values(name)
            return wanted.isEmpty || wanted.contains(value)
        }
        var matching = incidents().filter {
            allows("statuses[]", $0.status) && allows("service_ids[]", $0.service.id)
                && allows("team_ids[]", $0.service.teamID) && allows("urgencies[]", $0.urgency)
        }
        // `since` is taken to filter on the creation time. RFC 3339 in one time zone compares as text.
        if let since = values("since").first { matching = matching.filter { ($0.json["created_at"] as? String ?? "") >= since } }
        if values("sort_by") == ["resolved_at:desc"] {
            // RFC 3339 in one time zone sorts as text.
            matching.sort { ($0.json["resolved_at"] as? String ?? "") > ($1.json["resolved_at"] as? String ?? "") }
        }
        let limit = min(100, values("limit").first.flatMap(Int.init) ?? 25)
        let offset = values("offset").first.flatMap(Int.init) ?? 0
        let page = matching.dropFirst(offset).prefix(limit).map(\.json)
        return try body(["incidents": page, "limit": limit, "offset": offset, "more": offset + page.count < matching.count], 200)
    }
}

import Foundation

public enum AlertmanagerError: Error, Equatable, Sendable {
    case unreachable(address: String, detail: String)
    case timedOut(address: String)
    case rejected(status: Int, detail: String)
    case tooLarge(megabytes: Int)
    /// Something answered, but not in the shape of the Alertmanager v2 API.
    case malformed(String)
}

extension AlertmanagerError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unreachable(let address, _): "Could not reach Alertmanager at \(address)"
        case .timedOut(let address): "Alertmanager at \(address) timed out"
        case .rejected(let status, _): "Alertmanager answered with HTTP \(status)"
        case .tooLarge: "The response is too large"
        case .malformed: "The response is not from Alertmanager"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .unreachable(_, let detail): "Check that the port-forward is running, and the host and port of the scope. \(detail)"
        case .timedOut: "Check that the port-forward is still running, or narrow the scope."
        case .rejected(_, let detail), .malformed(let detail): detail
        case .tooLarge(let megabytes): "More than \(megabytes) MB came back. Narrow the scope so less data matches."
        }
    }
}

/// Performs one GET. Tests replace this with canned responses.
public protocol HTTPTransport: Sendable {
    func get(_ url: URL, headers: [String: String], timeout: TimeInterval) async throws -> (Data, status: Int)
}

public struct URLSessionTransport: HTTPTransport {
    private let session = URLSession(configuration: .ephemeral)

    public init() {}

    public func get(_ url: URL, headers: [String: String], timeout: TimeInterval) async throws -> (Data, status: Int) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// Reads alerts from an Alertmanager over plain HTTP, normally through a port-forward. Only ever sends GET.
public struct Alertmanager: Sendable {
    private let transport: HTTPTransport
    private let timeout: TimeInterval
    /// A response larger than this is refused instead of being decoded.
    private let maxBytes: Int

    public init(transport: HTTPTransport = URLSessionTransport(), timeout: TimeInterval = 30, maxBytes: Int = 48 << 20) {
        self.transport = transport
        self.timeout = timeout
        self.maxBytes = maxBytes
    }

    /// Every scope matcher becomes a `filter` parameter, so Alertmanager does the filtering.
    public static func alertsURL(_ scope: ValidatedScope) -> URL {
        var unreserved = CharacterSet.alphanumerics
        unreserved.insert(charactersIn: "-._~")
        var query = ["active=true", "silenced=true", "inhibited=true", "unprocessed=true"]
        query += scope.labelMatchers.map { "filter=" + ($0.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "") }
        // Validation limited the host and port to characters that cannot change the shape of the URL.
        return URL(string: "http://\(scope.scope.address)/api/v2/alerts?\(query.joined(separator: "&"))")!
    }

    public func alerts(_ scope: ValidatedScope) async throws -> [Alert] {
        let address = scope.scope.address
        let data: Data
        let status: Int
        do {
            (data, status) = try await transport.get(Self.alertsURL(scope), headers: [:], timeout: timeout)
        } catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .timedOut: throw AlertmanagerError.timedOut(address: address)
            default: throw AlertmanagerError.unreachable(address: address, detail: error.localizedDescription)
            }
        }
        guard data.count <= maxBytes else { throw AlertmanagerError.tooLarge(megabytes: maxBytes >> 20) }
        let preview = String(decoding: data.prefix(200), as: UTF8.self)
        guard (200..<300).contains(status) else { throw AlertmanagerError.rejected(status: status, detail: preview) }
        do {
            return try JSONDecoder().decode([Alert].self, from: data)
        } catch {
            throw AlertmanagerError.malformed("Expected a list of alerts from /api/v2/alerts. It starts with: \(preview)")
        }
    }
}

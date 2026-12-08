import CoreGraphics
import Foundation
import Testing

@testable import AlertmapCore

/// Stands in for the network. Records every request and answers from a closure.
final class MockTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []
    private var recordedHeaders: [[String: String]] = []
    let respond: @Sendable (URL) throws -> (Data, status: Int)

    init(respond: @escaping @Sendable (URL) throws -> (Data, status: Int)) {
        self.respond = respond
    }

    convenience init(body: String, status: Int = 200) {
        self.init { _ in (Data(body.utf8), status) }
    }

    var requests: [URL] { lock.withLock { recorded } }
    var headers: [[String: String]] { lock.withLock { recordedHeaders } }

    func get(_ url: URL, headers: [String: String], timeout: TimeInterval) async throws -> (Data, status: Int) {
        lock.withLock {
            recorded.append(url)
            recordedHeaders.append(headers)
        }
        return try respond(url)
    }
}

func scope(_ matchers: [Matcher], host: String = "localhost", port: Int = 9093) -> Scope {
    Scope(name: "Payments Production", host: host, port: port, matchers: matchers)
}

@Suite struct ScopeTests {
    @Test func rejectsEmptyAndUnrestrictedScopes() {
        #expect(throws: ScopeError.noMatchers) { try scope([]).validated(for: .labels) }
        #expect(throws: ScopeError.unrestricted) { try scope([Matcher(label: "namespace", op: .notEqual, value: "x")]).validated(for: .labels) }
        #expect(throws: ScopeError.unrestricted) { try scope([Matcher(label: "namespace", value: "")]).validated(for: .labels) }
        for pattern in [".*", ".+", "(.*)", "a|", "x*"] {
            #expect(throws: ScopeError.unrestricted) { try scope([Matcher(label: "namespace", op: .regex, value: pattern)]).validated(for: .labels) }
        }
        let matchers = [Matcher(label: "a", value: "b")]
        #expect(throws: ScopeError.missingHost) { try scope(matchers, host: "").validated(for: .labels) }
        for port in [0, -1, 65536] {
            #expect(throws: ScopeError.invalidPort) { try scope(matchers, port: port).validated(for: .labels) }
        }
    }

    @Test func rejectsUnsafeNamesAndValues() {
        #expect(throws: ScopeError.invalidLabel("name space")) { try scope([Matcher(label: "name space", value: "x")]).validated(for: .labels) }
        #expect(throws: ScopeError.invalidLabel("a\"}")) { try scope([Matcher(label: "a\"}", value: "x")]).validated(for: .labels) }
        #expect(throws: ScopeError.invalidLabel("namespace")) { try scope([Matcher(label: "namespace", value: "x")]).validated(for: .traceQL) }
        #expect(throws: ScopeError.invalidValue(label: "a")) { try scope([Matcher(label: "a", value: "x\ny")]).validated(for: .labels) }
        #expect(throws: ScopeError.invalidRegex(label: "a")) { try scope([Matcher(label: "a", op: .regex, value: "pay(")]).validated(for: .labels) }
        for host in ["http://localhost", "localhost:9093", "a/b", "user@host", "a b", "host?x", "[::1]/x"] {
            #expect(throws: ScopeError.invalidHost(host)) { try scope([Matcher(label: "a", value: "b")], host: host).validated(for: .labels) }
        }
    }

    @Test func rendersEveryMatcherAndEscapesValues() throws {
        let valid = try scope([
            Matcher(label: "cluster", value: "prod-east"),
            Matcher(label: "namespace", op: .regex, value: "pay.+"),
            Matcher(label: "team", op: .notEqual, value: #"a"b\c"#),
        ]).validated(for: .labels)
        #expect(valid.labelMatchers == [#"cluster="prod-east""#, #"namespace=~"pay.+""#, #"team!="a\"b\\c""#])

        let traces = try scope([
            Matcher(label: "resource.k8s.cluster.name", value: "prod-east"),
            Matcher(label: "span.http.route", op: .notRegex, value: "/health.*"),
        ]).validated(for: .traceQL)
        #expect(traces.traceQLConditions == [#"resource.k8s.cluster.name = "prod-east""#, #"span.http.route !~ "/health.*""#])
    }

    @Test func keyChangesWithConnectionAndMatchers() {
        let base = scope([Matcher(label: "a", value: "1"), Matcher(label: "b", value: "2")])
        var reordered = base
        reordered.matchers.reverse()
        var other = base
        other.matchers[0].value = "9"
        var moved = base
        moved.port = 9094
        #expect(base.key == reordered.key)
        #expect(base.key != other.key)
        #expect(base.key != moved.key)
    }

    @Test func storeRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("scopes.json")
        let store = ScopeStore(url: url)
        #expect(store.load().isEmpty)
        let saved = [scope([Matcher(label: "namespace", op: .regex, value: "pay.+")])]
        try store.save(saved)
        let loaded = store.load()
        #expect(loaded.map(\.id) == saved.map(\.id))
        #expect(loaded[0].key == saved[0].key)
        #expect(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains(#""operator" : "=~""#))
    }

    @Test func importReplacesScopesAndKeepsABackup() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ScopeStore(url: folder.appendingPathComponent("scopes.json"))
        try store.save([scope([Matcher(label: "namespace", value: "old")])])
        let incoming = [scope([Matcher(label: "namespace", value: "new")])]
        let result = try store.replace(with: store.encode(incoming), dialect: .labels)
        #expect(result.map(\.id) == incoming.map(\.id))
        #expect(store.load().map(\.key) == incoming.map(\.key))
        let backups = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("scopes-backup-") }
        #expect(backups.count == 1)
    }

    @Test func importRefusesBadFilesAndChangesNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ScopeStore(url: folder.appendingPathComponent("scopes.json"))
        let kept = [scope([Matcher(label: "namespace", value: "keep")])]
        try store.save(kept)

        #expect(throws: ScopeFileError.unreadable) { try store.replace(with: Data("{}".utf8), dialect: .labels) }
        #expect(throws: ScopeFileError.unsupportedVersion(2)) {
            try store.replace(with: Data(#"{"version":2,"scopes":[]}"#.utf8), dialect: .labels)
        }
        let one = scope([Matcher(label: "namespace", value: "a")])
        #expect(throws: ScopeFileError.duplicateID) { try store.replace(with: store.encode([one, one]), dialect: .labels) }
        let everything = try store.encode([scope([Matcher(label: "namespace", op: .regex, value: ".*")])])
        #expect(throws: ScopeFileError.self) { try store.replace(with: everything, dialect: .labels) }
        #expect(store.load().map(\.key) == kept.map(\.key))
    }

    @Test func scopesWithoutAnAddressGetTheDefaultOne() throws {
        let json = """
            {"version":1,"scopes":[{"id":"D74453B8-06B6-4AD8-870F-9A10B8FA9AA1","name":"A","context":"prod",
             "datasourceUID":"abc","matchers":[{"label":"namespace","operator":"=","value":"a"}]}]}
            """
        let scopes = try ScopeStore(url: URL(fileURLWithPath: "/dev/null")).decode(Data(json.utf8), dialect: .labels)
        #expect(scopes.first?.address == "localhost:9093")
    }
}

@Suite struct TreemapTests {
    @Test func tilesFillTheRectangle() {
        let rect = CGRect(x: 0, y: 0, width: 400, height: 300)
        let rects = Treemap.squarify([6, 6, 4, 3, 2, 2, 1], in: rect)
        let area = rects.reduce(0) { $0 + $1.width * $1.height }
        #expect(abs(area - rect.width * rect.height) < 0.01)
        #expect(rects.allSatisfy { rect.insetBy(dx: -0.01, dy: -0.01).contains($0) })
    }

    @Test func scoresScaleAndGroupsTakeTheirWorstChild() {
        #expect(Score.scaled(0.5, middle: 1, top: 24) == 0.25)
        #expect(Score.scaled(1, middle: 1, top: 24) == 0.5)
        #expect(Score.scaled(48, middle: 1, top: 24) == 1)
        #expect(Score.tileSize(1, largest: 1000) == 20)
        let children = [
            TreeNode(id: "a", name: "a", kind: "x", size: 1, score: nil, entityID: "a"),
            TreeNode(id: "b", name: "b", kind: "x", size: 3, score: 0.5, entityID: "b", warningCount: 1),
        ]
        let group = TreeNode.group(id: "g", name: "g", kind: "Group", children: children, noun: "thing")
        #expect(group.score == 0.5)
        #expect(group.children.map(\.id) == ["b", "a"])
        #expect(group.detail == "2 things")
        #expect(TreeNode.group(id: "g", name: "g", kind: "Group", children: [children[0]], noun: "thing").score == nil)
        #expect(group.leaf(forEntity: "a")?.id == "a")
    }
}

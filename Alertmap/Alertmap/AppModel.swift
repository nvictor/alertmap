import AlertmapCore
import Observation
import SwiftUI

@MainActor
@Observable
final class AppModel {
    struct Blocker: Equatable {
        enum Action { case retry, scopes }
        var title: String
        var detail: String
        var symbol: String
        var action: Action
    }

    enum Phase: Equatable {
        case loading
        case loaded
        /// Nothing can be shown until the user does something: set up a scope, start the port-forward.
        case blocked(Blocker)
    }

    // MARK: Settings (persisted)

    /// Seconds between refreshes. Zero turns auto refresh off.
    var refreshInterval: Int { didSet { defaults.set(refreshInterval, forKey: "refreshInterval"); if refreshInterval != oldValue { reload() } } }
    var paletteID: String { didSet { defaults.set(paletteID, forKey: "palette") } }
    var showInspector: Bool { didSet { defaults.set(showInspector, forKey: "showInspector") } }
    var settings: MapSettings {
        didSet {
            guard settings != oldValue else { return }
            defaults.set(try? JSONEncoder().encode(settings), forKey: "mapSettings")
            if settings.grouping != oldValue.grouping || settings.pagerDutyGrouping != oldValue.pagerDutyGrouping { zoomID = nil }
            if !dataChanged() { rebuild() }
        }
    }
    var scopes: [Scope] {
        didSet {
            guard scopes != oldValue, !demo else { return }
            // Mock scopes live in memory, so the saved ones are left alone.
            if !mockPagerDuty {
                do { try store.save(scopes) } catch { refreshError = "Scopes could not be saved: \(error.localizedDescription)" }
            }
            dataChanged()
        }
    }
    var selectedScopeID: UUID? {
        didSet {
            if !mockPagerDuty { defaults.set(selectedScopeID?.uuidString, forKey: "selectedScope") }
            dataChanged()
        }
    }

    // MARK: State

    private(set) var phase: Phase = .loading
    private(set) var snapshot: Snapshot?
    private(set) var tree = TreeNode.empty(AppInfo.name)
    private(set) var isRefreshing = false
    /// Set when a refresh fails while older data of the same scope is still on screen.
    private(set) var refreshError: String?
    var zoomID: String?
    var selectedEntityID: String?
    /// The Settings tab to show next time Settings opens.
    var settingsTab = "general"

    private let client = Alertmanager()
    let demo = ProcessInfo.processInfo.arguments.contains("--demo")
    /// Answers PagerDuty requests locally, for use without an account.
    let mockPagerDuty = ProcessInfo.processInfo.arguments.contains("--mock-pagerduty")
    private let pagerDuty: PagerDuty
    private let store = ScopeStore(appName: AppInfo.name)
    private let defaults = UserDefaults.standard
    private var loop: Task<Void, Never>?
    private var generation = 0
    /// Scope plus query settings of the data on screen. Data is dropped the moment this changes.
    private var dataKey: String?

    init() {
        pagerDuty =
            ProcessInfo.processInfo.arguments.contains("--mock-pagerduty")
            ? PagerDuty(transport: MockPagerDuty(), apiKey: { "mock" }) : PagerDuty()
        refreshInterval = defaults.object(forKey: "refreshInterval") as? Int ?? AppInfo.defaultRefresh
        paletteID = defaults.string(forKey: "palette") ?? Palette.classic.id
        showInspector = defaults.object(forKey: "showInspector") as? Bool ?? true
        settings = defaults.data(forKey: "mapSettings").flatMap { try? JSONDecoder().decode(MapSettings.self, from: $0) } ?? MapSettings()
        if demo {
            scopes = [Demo.scope]
            selectedScopeID = Demo.scope.id
        } else if mockPagerDuty {
            scopes = MockPagerDuty.scopes
            selectedScopeID = MockPagerDuty.scopes.first?.id
        } else {
            scopes = store.load()
            selectedScopeID = defaults.string(forKey: "selectedScope").flatMap(UUID.init)
        }
        dataKey = currentKey
    }

    // MARK: Derived

    var palette: Palette { Palette.named(paletteID) }
    var selectedScope: Scope? { scopes.first { $0.id == selectedScopeID } }
    /// Nil until the selected scope passes validation. No telemetry query runs without it.
    var validScope: ValidatedScope? { try? selectedScope?.validated(for: AppInfo.dialect) }
    var zoomNode: TreeNode { zoomID.flatMap(tree.find) ?? tree }
    var breadcrumb: [TreeNode] { tree.path(to: zoomNode.id) ?? [tree] }
    var notes: [String] { snapshot?.notes(settings) ?? [] }
    var source: AlertSource { selectedScope?.source ?? .alertmanager }
    /// The settings the map is built with: grouping depends on the source of the scope.
    var mapSettings: MapSettings { settings.resolved(for: source) }
    private var currentKey: String? { selectedScope.map { $0.key + "\u{1D}" + mapSettings.queryKey } }

    // MARK: Loading

    func start() {
        guard loop == nil else { return }
        reload()
    }

    /// Refreshes now and restarts the timer. The loop awaits each refresh, so refreshes never overlap.
    func reload() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                guard let interval = self?.refreshInterval, interval > 0 else { return }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    // MARK: Scope files

    func exportScopes() throws -> Data { try store.encode(scopes) }

    /// Checks a file before asking to replace anything.
    func checkScopes(_ data: Data) throws -> [Scope] { try store.decode(data, dialect: AppInfo.dialect) }

    func importScopes(_ data: Data) throws {
        let imported = try store.decode(data, dialect: AppInfo.dialect)
        scopes = mockPagerDuty ? imported : try store.replace(with: data, dialect: AppInfo.dialect)
        if selectedScope == nil { selectedScopeID = nil }
    }

    /// Drops everything on screen when the scope or the query settings changed, then loads again.
    @discardableResult
    private func dataChanged() -> Bool {
        guard currentKey != dataKey else { return false }
        dataKey = currentKey
        // In-flight work belongs to the old scope. Cancel it and ignore whatever still arrives.
        loop?.cancel()
        generation += 1
        snapshot = nil
        zoomID = nil
        selectedEntityID = nil
        refreshError = nil
        phase = .loading
        rebuild()
        reload()
        return true
    }

    private func refresh() async {
        generation += 1
        let current = generation
        isRefreshing = true
        defer { if current == generation { isRefreshing = false } }

        if demo {
            show(Demo.snapshot(settings: settings))
            return
        }
        do {
            guard let scope = selectedScope else {
                phase = .blocked(
                    Blocker(
                        title: scopes.isEmpty ? "Create a scope" : "Choose a scope",
                        detail: "\(AppInfo.name) reads Alertmanager or PagerDuty inside a named scope: the source, and matchers that narrow the data. Nothing is fetched until one is selected.",
                        symbol: "scope", action: .scopes))
                return
            }
            let valid: ValidatedScope
            do {
                valid = try scope.validated(for: AppInfo.dialect)
            } catch {
                phase = .blocked(
                    Blocker(title: "\"\(scope.name)\" is not a usable scope", detail: error.localizedDescription, symbol: "scope", action: .scopes))
                return
            }
            let fresh = try await Loader.load(client: client, pagerDuty: pagerDuty, scope: valid, settings: settings)
            // A scope switch may have started a newer refresh while this one was in flight.
            guard current == generation, !Task.isCancelled else { return }
            show(fresh)
        } catch is CancellationError {
            return
        } catch {
            guard current == generation, !Task.isCancelled else { return }
            let failure = Self.describe(error)
            if snapshot != nil {
                // Keep the last good map of this scope on screen and say it is stale.
                refreshError = "\(failure.title). \(failure.detail)"
            } else {
                phase = .blocked(failure)
            }
        }
    }

    private func show(_ fresh: Snapshot) {
        // Late data from another scope is never shown as the current one.
        guard fresh.scopeKey == selectedScope?.key else { return }
        snapshot = fresh
        refreshError = nil
        phase = .loaded
        rebuild()
        if let selectedEntityID, tree.leaf(forEntity: selectedEntityID) == nil { self.selectedEntityID = nil }
        if let zoomID, tree.find(zoomID) == nil { self.zoomID = nil }
    }

    private func rebuild() {
        guard let snapshot else {
            tree = TreeNode.empty(selectedScope?.name ?? AppInfo.name)
            return
        }
        tree = TreeBuilder.build(snapshot, settings: mapSettings, name: selectedScope?.name ?? AppInfo.name)
    }

    static func describe(_ error: Error) -> Blocker {
        let title = (error as? LocalizedError)?.errorDescription ?? "The data could not be loaded"
        let detail = (error as? LocalizedError)?.recoverySuggestion ?? error.localizedDescription
        switch error as? PagerDutyError {
        case .missingKey, .unauthorized:
            return Blocker(title: title, detail: detail, symbol: "key", action: .scopes)
        default:
            break
        }
        switch error as? AlertmanagerError {
        case .unreachable, .timedOut:
            return Blocker(title: title, detail: detail, symbol: "wifi.exclamationmark", action: .scopes)
        default:
            return Blocker(title: title, detail: detail, symbol: "exclamationmark.triangle", action: .retry)
        }
    }

    // MARK: Navigation

    func zoom(into id: String?) {
        zoomID = (id == tree.id) ? nil : id
    }

    /// One level up. Deselects first when an entity is selected.
    func zoomOut() {
        if selectedEntityID != nil {
            selectedEntityID = nil
        } else if breadcrumb.count > 1 {
            zoom(into: breadcrumb[breadcrumb.count - 2].id)
        }
    }

    func select(entity id: String?) {
        selectedEntityID = (id == selectedEntityID) ? nil : id
        if selectedEntityID != nil { showInspector = true }
    }

    /// Adds or removes a grouping label. New labels go to the innermost level.
    func toggleGrouping(_ label: String) {
        var grouping = mapSettings.grouping
        if let index = grouping.firstIndex(of: label) {
            grouping.remove(at: index)
        } else {
            grouping.append(label)
        }
        settings.setGrouping(grouping, for: source)
    }
}

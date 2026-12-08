import AlertmapCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.settingsTab) {
            GeneralSettings().fixedSettingsTab().tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            ScopeSettings().tabItem { Label("Scopes", systemImage: "scope") }.tag("scopes")
            MappingSettings().fixedSettingsTab().tabItem { Label("Mapping", systemImage: "tag") }.tag("mapping")
            AppearanceSettings().fixedSettingsTab().tabItem { Label("Appearance", systemImage: "paintpalette") }.tag("appearance")
            UpdateSettings().fixedSettingsTab().tabItem { Label("Updates", systemImage: "arrow.down.circle") }.tag("updates")
        }
        .formStyle(.grouped)
    }
}

private extension View {
    /// Tabs other than Scopes keep a fixed width and fit their content height.
    func fixedSettingsTab() -> some View {
        frame(width: 620).fixedSize(horizontal: false, vertical: true)
    }
}

/// SwiftUI leaves the Settings window fixed and rewrites its style mask, so `.resizable` is
/// re-applied for as long as this view is in the window.
private struct ResizableWindow: NSViewRepresentable {
    final class Probe: NSView {
        private var observation: NSKeyValueObservation?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            observation = nil
            window?.styleMask.remove(.resizable)
            observation = newWindow?.observe(\.styleMask, options: [.initial]) { window, _ in
                MainActor.assumeIsolated {
                    if !window.styleMask.contains(.resizable) { window.styleMask.insert(.resizable) }
                }
            }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        Form {
            Section("Refresh") {
                Picker("Refresh every", selection: $model.refreshInterval) {
                    Text("Off").tag(0)
                    Text("30 seconds").tag(30)
                    Text("1 minute").tag(60)
                    Text("5 minutes").tag(300)
                }
            }
        }
    }
}

/// Create, edit, and delete named scopes. A draft is edited and only replaces the scope when it is valid.
private struct ScopeSettings: View {
    @Environment(AppModel.self) private var model
    @State private var selection: UUID?
    @State private var draft = Scope()
    @State private var importing = false
    @State private var exporting: ScopesDocument?
    @State private var pending: (data: Data, count: Int)?
    @State private var fileError: String?
    @State private var apiKey = ""
    @State private var keyStatus = ""

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                List(model.scopes, selection: $selection) { scope in
                    Text(scope.name.isEmpty ? "Untitled" : scope.name).tag(scope.id)
                }
                Divider()
                HStack(spacing: 2) {
                    Button(action: add) { Image(systemName: "plus") }.help("New scope")
                    Button(action: remove) { Image(systemName: "minus") }.disabled(selection == nil).help("Delete scope")
                    Spacer()
                    Menu {
                        Button("Import Scopes…") { importing = true }.disabled(model.demo)
                        Button("Export Scopes…") { export() }.disabled(model.scopes.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Import or export scopes as JSON")
                }
                .buttonStyle(.borderless).padding(6)
            }
            .frame(width: 170)
            Divider()
            if selection != nil {
                editor
            } else {
                ContentUnavailableView(
                    "No scope selected", systemImage: "scope",
                    description: Text("A scope names where alerts come from, and the matchers every query must carry."))
            }
        }
        .frame(minWidth: 620, maxWidth: .infinity, minHeight: 430, maxHeight: .infinity)
        .background(ResizableWindow())
        .onAppear { selection = selection ?? model.selectedScopeID ?? model.scopes.first?.id }
        .onChange(of: selection, initial: true) { load() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { read($0) }
        .fileExporter(
            isPresented: Binding(get: { exporting != nil }, set: { if !$0 { exporting = nil } }),
            document: exporting, contentType: .json, defaultFilename: "\(AppInfo.name) Scopes"
        ) { result in
            if case .failure(let error) = result { fileError = error.localizedDescription }
        }
        .confirmationDialog(
            "Replace all scopes?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible
        ) {
            Button("Replace", role: .destructive) { confirmImport() }
        } message: {
            Text("Scopes in the file: \(pending?.count ?? 0). Scopes replaced: \(model.scopes.count). A backup of the current file is kept.")
        }
        .alert("Scopes file", isPresented: Binding(get: { fileError != nil }, set: { if !$0 { fileError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(fileError ?? "")
        }
    }

    private func export() {
        do {
            exporting = ScopesDocument(data: try model.exportScopes())
        } catch {
            fileError = error.localizedDescription
        }
    }

    private func read(_ result: Result<URL, Error>) {
        do {
            let data = try Data(contentsOf: result.get())
            pending = (data, try model.checkScopes(data).count)
        } catch {
            fileError = error.localizedDescription
        }
    }

    private func confirmImport() {
        guard let data = pending?.data else { return }
        pending = nil
        do {
            try model.importScopes(data)
            selection = model.selectedScopeID ?? model.scopes.first?.id
            load()
        } catch {
            fileError = error.localizedDescription
        }
    }

    private var problem: String? {
        do {
            _ = try draft.validated(for: AppInfo.dialect)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Zero stands for an empty or unreadable port, which validation refuses.
    private var port: Binding<String> {
        Binding(get: { draft.port == 0 ? "" : String(draft.port) }, set: { draft.port = Int($0) ?? 0 })
    }

    private var editor: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name, prompt: Text("Payments Production"))
            }
            Section {
                Picker("Source", selection: source) {
                    ForEach(AlertSource.allCases) { Text($0.title).tag($0) }
                }
            }
            if draft.source == .alertmanager {
                alertmanagerFields
            } else {
                pagerDutyFields
            }
            Section {
                ForEach($draft.matchers) { $matcher in
                    HStack(spacing: 6) {
                        if draft.source == .alertmanager {
                            TextField("Label", text: $matcher.label, prompt: Text(AppInfo.matcherHint)).labelsHidden().frame(minWidth: 190)
                            Picker("Operator", selection: $matcher.op) {
                                ForEach(MatchOperator.allCases) { Text($0.rawValue).tag($0) }
                            }
                            .labelsHidden().frame(width: 62)
                        } else {
                            Picker("Field", selection: $matcher.label) {
                                ForEach(PagerDutyField.allCases) { Text($0.rawValue).tag($0.rawValue) }
                            }
                            .labelsHidden().frame(width: 190)
                            Text("=").frame(width: 62)
                        }
                        TextField("Value", text: $matcher.value, prompt: Text("value")).labelsHidden()
                        Button {
                            draft.matchers.removeAll { $0.id == matcher.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless).help("Remove matcher")
                    }
                }
                Button("Add Matcher") { draft.matchers.append(newMatcher(draft.source)) }
            } header: {
                Text("Matchers")
            } footer: {
                if draft.source == .alertmanager {
                    Text("All matchers are sent with every query, so the backend only returns this subset. A scope that matches everything is refused.")
                } else {
                    Text("At least one service_id or team_id. Values of the same field add up, different fields narrow. urgency is high or low.")
                }
            }
            Section {
                HStack {
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    } else if isSaved {
                        Label("Saved", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Revert") { load() }.disabled(isSaved)
                    Button("Save") { save() }.disabled(problem != nil || isSaved).keyboardShortcut(.defaultAction)
                    Button("Use") { model.selectedScopeID = draft.id }
                        .disabled(!isSaved || problem != nil || model.selectedScopeID == draft.id)
                        .help("Make this the active scope")
                }
            }
        }
    }

    private var alertmanagerFields: some View {
        Section {
            TextField("Host", text: $draft.host, prompt: Text(Scope.defaultHost))
            TextField("Port", text: port, prompt: Text(String(Scope.defaultPort)))
        } header: {
            Text("Alertmanager")
        } footer: {
            Text("The local end of a port-forward, such as `kubectl port-forward svc/alertmanager 9093`. Connects over HTTP.")
        }
    }

    /// One key for every PagerDuty scope, saved on its own and not part of the scope.
    private var pagerDutyFields: some View {
        Section {
            if model.mockPagerDuty {
                Text("Mock mode: no key is needed and nothing is sent to PagerDuty.").foregroundStyle(.secondary)
            } else {
                HStack {
                    SecureField("API key", text: $apiKey, prompt: Text("Leave empty to remove"))
                    Button("Save Key") { saveKey() }
                }
                if !keyStatus.isEmpty { Text(keyStatus).font(.caption).foregroundStyle(.secondary) }
            }
        } header: {
            Text("PagerDuty")
        } footer: {
            Text("A read-only REST API key, kept in the keychain and shared by all PagerDuty scopes. Connects to \(PagerDuty.host).")
        }
    }

    private func saveKey() {
        let saved = APIKeyStore.pagerDuty.save(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
        keyStatus = saved ? (apiKey.isEmpty ? "Key removed" : "Key saved") : "The keychain refused the key"
        apiKey = ""
        if saved { model.reload() }
    }

    /// Matchers do not carry over between sources, because their labels mean different things.
    private var source: Binding<AlertSource> {
        Binding(
            get: { draft.source },
            set: {
                guard $0 != draft.source else { return }
                draft.source = $0
                draft.matchers = [newMatcher($0)]
            })
    }

    private func newMatcher(_ source: AlertSource) -> Matcher {
        Matcher(label: source == .pagerDuty ? PagerDutyField.serviceID.rawValue : "", value: "")
    }

    private var isSaved: Bool { model.scopes.first { $0.id == draft.id } == draft }

    private func load() {
        if let scope = model.scopes.first(where: { $0.id == selection }) { draft = scope }
    }

    private func save() {
        if let index = model.scopes.firstIndex(where: { $0.id == draft.id }) { model.scopes[index] = draft }
        if model.selectedScopeID == nil { model.selectedScopeID = draft.id }
    }

    private func add() {
        let scope = Scope(name: "New Scope", matchers: [Matcher(label: "", value: "")])
        model.scopes.append(scope)
        selection = scope.id
    }

    private func remove() {
        model.scopes.removeAll { $0.id == selection }
        if model.selectedScopeID == selection { model.selectedScopeID = nil }
        selection = model.scopes.first?.id
    }
}

private struct AppearanceSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section("Color Scheme") {
                ForEach(Palette.all) { palette in
                    Button {
                        model.paletteID = palette.id
                    } label: {
                        HStack(spacing: 12) {
                            RoundedRectangle(cornerRadius: 4).fill(palette.gradient).frame(width: 150, height: 16)
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.15)))
                            Text(palette.name)
                            Spacer()
                            if palette.id == model.palette.id {
                                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(palette.id == model.palette.id ? .isSelected : [])
                }
            }
        }
    }
}

private struct UpdateSettings: View {
    @EnvironmentObject private var updater: AppUpdater

    var body: some View {
        Form {
            Section {
                Toggle("Check for updates automatically", isOn: $updater.automaticallyChecksForUpdates)
                LabeledContent("Version", value: version)
                Button("Check Now") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            } footer: {
                if !updater.isConfigured {
                    Text("Updates are off in local builds. Release builds carry the update key.")
                }
            }
        }
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

/// A text field that edits a list as comma-separated text.
struct ListField: View {
    let title: String
    @Binding var values: [String]
    @State private var text = ""

    var body: some View {
        TextField(title, text: $text)
            .onAppear { text = values.joined(separator: ", ") }
            .onSubmit(commit)
            .onChange(of: text) { commit() }
    }

    private func commit() {
        let parsed = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if parsed != values { values = parsed }
    }
}

/// The bytes of an exported scopes file.
private struct ScopesDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

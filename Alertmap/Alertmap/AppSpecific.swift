import AlertmapCore
import SwiftUI

/// Everything that is about alerts rather than about the map. The other files are the same in Logmap and Tracemap.
enum AppText {
    static func emptyTitle(_ source: AlertSource) -> String { "No matching \(source.noun)s" }

    static func emptyDetail(_ source: AlertSource) -> String {
        switch source {
        case .alertmanager:
            "Alertmanager reports no alerts for this scope. That is not proof the environment is healthy: alerts may be missing, misrouted, or labeled differently."
        case .pagerDuty:
            "PagerDuty reports no incidents to show for this scope. That is not proof the environment is healthy: check the service and team IDs."
        }
    }
}

/// The only time window: how far back resolved PagerDuty incidents are included.
struct ToolbarExtras: View {
    @Environment(AppModel.self) private var model

    private static let windows: [(minutes: Int, title: String)] = [
        (15, "15 minutes"), (30, "30 minutes"), (60, "hour"), (180, "3 hours"), (360, "6 hours"), (1440, "24 hours"), (10080, "7 days"),
    ]

    var body: some View {
        @Bindable var model = model
        if model.source == .pagerDuty {
            Menu {
                Picker("Incidents", selection: $model.settings.pagerDutyResolvedMinutes) {
                    Text("Open only").tag(Int?.none)
                    ForEach(Self.windows, id: \.minutes) { window in
                        Text("Open and resolved in the last \(window.title)").tag(Int?.some(window.minutes))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Include Resolved", systemImage: model.settings.pagerDutyResolvedMinutes == nil ? "checkmark.circle" : "checkmark.circle.fill")
            }
            .help("Include resolved incidents")
        }
    }
}

struct MappingSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                TextField("Severity label", text: $model.settings.severity.label)
                ListField(title: "Critical values", values: $model.settings.severity.critical)
                ListField(title: "Warning values", values: $model.settings.severity.warning)
                ListField(title: "Info values", values: $model.settings.severity.info)
            } header: {
                Text("Severity")
            } footer: {
                Text("Comma-separated, case ignored. A value that is not listed is shown as unknown, never as fine.")
            }
            Section {
                TextField("Tile label", text: $model.settings.entityLabel)
            } header: {
                Text("Tiles")
            } footer: {
                Text("Alerts that share this label inside a group form one tile. Tile size is the number of alert instances.")
            }
            Section("Duration") {
                Stepper(value: $model.settings.lingeringHours, in: 0.25...model.settings.longRunningHours, step: 0.25) {
                    LabeledContent("Lingering after", value: "\(Format.number(model.settings.lingeringHours)) h")
                }
                Stepper(value: $model.settings.longRunningHours, in: model.settings.lingeringHours...720, step: 1) {
                    LabeledContent("Long-running after", value: "\(Format.number(model.settings.longRunningHours)) h")
                }
            }
        }
    }
}

/// The alerts behind one tile.
struct EntityDetail: View {
    @Environment(AppModel.self) private var model
    let entityID: String

    private func shared(_ alerts: [AlertmapCore.Alert]) -> Set<String> {
        guard let first = alerts.first, alerts.count > 1 else { return ["alertname"] }
        return Set(first.labels.filter { pair in alerts.allSatisfy { $0.labels[pair.key] == pair.value } }.keys)
    }

    var body: some View {
        if let snapshot = model.snapshot, let group = TreeBuilder.entity(entityID, in: snapshot, settings: model.mapSettings) {
            Form {
                Section {
                    ForEach(group.path, id: \.label) { step in
                        LabeledContent(step.label, value: step.value.isEmpty ? "(none)" : step.value)
                    }
                    if model.source == .pagerDuty {
                        LabeledContent("Triggered", value: "\(group.alerts.filter { $0.state == .active }.count)")
                        LabeledContent("Acknowledged", value: "\(group.alerts.filter { $0.state == .acknowledged }.count)")
                        LabeledContent("Resolved", value: "\(group.alerts.filter { $0.state == .resolved }.count)")
                    } else {
                        LabeledContent("Active", value: "\(group.alerts.filter { $0.state == .active }.count)")
                        LabeledContent("Suppressed", value: "\(group.alerts.filter(\.isSuppressed).count)")
                    }
                } header: {
                    EntityHeader(title: group.name.isEmpty ? "(no \(model.settings.entityLabel))" : group.name, subtitle: Format.count(group.alerts.count, model.source == .pagerDuty ? "incident" : "alert instance"))
                }
                Section("Instances") {
                    ForEach(group.alerts) { alert in
                        AlertRow(item: alert, now: snapshot.fetchedAt, shared: shared(group.alerts))
                    }
                }
            }
        } else {
            ContentUnavailableView("No longer reported", systemImage: "bell.slash")
        }
    }
}

private struct AlertRow: View {
    @Environment(AppModel.self) private var model
    let item: AlertmapCore.Alert
    let now: Date
    /// Labels every instance of the group agrees on. They do not tell instances apart.
    let shared: Set<String>
    @State private var expanded = false

    var body: some View {
        let tier = model.settings.severity.tier(item)
        DisclosureGroup(isExpanded: $expanded) {
            if let starts = item.startsAt {
                LabeledContent("Started", value: starts.formatted(date: .abbreviated, time: .standard))
            }
            if item.state == .resolved, let ends = item.endsAt {
                LabeledContent("Resolved", value: ends.formatted(date: .abbreviated, time: .standard))
            }
            if !item.receivers.isEmpty { LabeledContent("Receivers", value: item.receivers.joined(separator: ", ")) }
            if item.isSuppressed {
                // Suppression is an Alertmanager state. The alert is still firing.
                if !item.silencedBy.isEmpty { LabeledContent("Silenced by", value: item.silencedBy.joined(separator: ", ")) }
                if !item.inhibitedBy.isEmpty { LabeledContent("Inhibited by", value: item.inhibitedBy.joined(separator: ", ")) }
                if !item.mutedBy.isEmpty { LabeledContent("Muted by", value: item.mutedBy.joined(separator: ", ")) }
            }
            if let text = item.generatorURL, let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                Link(destination: url) { Label("Open source", systemImage: "arrow.up.right.square") }
            }
            KeyValueList(pairs: item.annotations.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
            KeyValueList(pairs: item.labels.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
        } label: {
            HStack(spacing: 8) {
                Circle().fill(model.palette.fill(item.isSuppressed || item.state == .resolved ? nil : tier?.score)).frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    Text(subtitle(tier)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The labels that tell instances of one alert apart.
    private var title: String {
        let rest = item.labels.filter { !shared.contains($0.key) }.sorted { $0.key < $1.key }.prefix(2)
        return rest.isEmpty ? item.name : rest.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    }

    private func subtitle(_ tier: SeverityConfig.Tier?) -> String {
        let state = model.source == .pagerDuty && item.state == .active ? "Triggered" : item.state.title
        var parts = [tier?.title ?? "Unknown severity", state]
        if let starts = item.startsAt {
            if item.state == .resolved {
                if let ends = item.endsAt { parts.append("lasted \(Format.age(ends.timeIntervalSince(starts)))") }
            } else {
                parts.append("for \(Format.age(now.timeIntervalSince(starts)))")
            }
        }
        return parts.joined(separator: " · ")
    }
}

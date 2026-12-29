import ReiNeoKit
import SwiftUI

struct DashboardLink: View {
    var body: some View {
        NavigationLink {
            DashboardView()
        } label: {
            RowLabel("Dashboard", "rectangle.grid.2x2.fill", .indigo)
        }
        .accessibilityIdentifier("dashboard")
    }
}

extension DashboardWidget {
    fileprivate var appearance: (String, String, Color) {
        switch code {
        case 1: ("Weather", "cloud.sun.fill", .blue)
        case 2: ("To-Dos", "checklist", .indigo)
        case 3: ("Schedule", "calendar", .red)
        case 4: ("Stocks", "chart.xyaxis.line", .green)
        case 5: ("Mail", "envelope.fill", .blue)
        case 6: ("World Clock", "globe", .orange)
        case 7: ("Office Buddy", "briefcase.fill", .brown)
        case 8: ("Health", "heart.fill", .pink)
        case 9: ("News", "newspaper.fill", .red)
        default: ("Widget \(code)", "square.dashed", .gray)
        }
    }
}

struct DashboardView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var original: DashboardLayout?
    @State private var draft: DashboardLayout?
    @State private var selectingCity = false
    @State private var saving = false
    @State private var discard = false
    private var state: DashboardState { model.state.dashboard }
    private var busy: Bool { state.phase != .idle }
    private var edited: Bool { draft != original }

    var body: some View {
        Group {
            if !model.connected {
                ContentUnavailableView(
                    "Glasses Disconnected", systemImage: "eyeglasses",
                    description: Text("Reconnect your glasses to edit the dashboard."))
            } else if let layout = Binding($draft) {
                editor(layout)
            } else if let issue = state.issue, !busy {
                ContentUnavailableView {
                    Label("Dashboard Unavailable", systemImage: "rectangle.grid.2x2")
                } description: {
                    Text(issue)
                } actions: {
                    Button("Try Again", action: reload).buttonStyle(.glass)
                }
            } else {
                ProgressView("Reading dashboard…")
            }
        }
        .navigationTitle("Dashboard")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if let draft, let original, model.connected {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task { await model.runtime.saveDashboard(draft, replacing: original) }
                    }
                    .accessibilityIdentifier("save-dashboard")
                    .disabled(!edited || busy || original != state.layout)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        if edited { discard = true } else { reload() }
                    }.disabled(busy)
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) { EditButton().disabled(busy || draft.widgets.isEmpty) }
                ToolbarItem(placement: .bottomBar) {
                    addWidget(draft).disabled(busy)
                }
            }
        }
        .onChange(of: model.connected, initial: true) { _, connected in
            if connected {
                reload()
            } else {
                selectingCity = false
                saving = false
            }
        }
        .onChange(of: state) { _, updated in
            guard updated.phase == .idle else { return }
            if saving {
                saving = false
                if updated.issue == nil, updated.layout?.widgets == draft?.widgets,
                    updated.layout?.style == draft?.style, updated.layout?.enabled == draft?.enabled
                {
                    dismiss()
                    return
                }
            }
            if !edited {
                original = updated.layout
                draft = updated.layout
            }
        }
        .confirmationDialog("Discard unsaved changes?", isPresented: $discard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive, action: reload)
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $selectingCity) {
            ClockCities(current: Set(draft?.widgets.compactMap(\.zone) ?? [])) { identifier in
                draft?.widgets.append(DashboardWidget(zone: identifier))
            }
        }
    }

    private func reload() {
        original = nil
        draft = nil
        saving = false
        Task { await model.runtime.refreshDashboard() }
    }

    private func editor(_ layout: Binding<DashboardLayout>) -> some View {
        List {
            if let issue = state.issue ?? state.clockIssue {
                Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
            if original != state.layout {
                Section {
                    Button("Review Current Layout") { discard = true }
                } footer: {
                    Text("The dashboard on your glasses changed while you were editing.")
                }
            }
            Section {
                Toggle("Show Widgets", isOn: layout.enabled)
                LabeledContent("Style") {
                    Picker("Style", selection: layout.style) {
                        ForEach(1...4, id: \.self) { style in Text("\(style)").tag(style) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 210)
                }
            }
            Section {
                if layout.wrappedValue.widgets.isEmpty {
                    Text("Tap + to add a widget.").foregroundStyle(.secondary)
                }
                ForEach(layout.wrappedValue.widgets) { widget in
                    let (title, symbol, color) = widget.appearance
                    if let id = widget.zone, let zone = TimeZone(identifier: id) {
                        LabeledContent {
                            CityTime(zone: zone)
                        } label: {
                            RowLabel(DashboardWidget.city(id), symbol, color)
                        }
                    } else {
                        RowLabel(title, symbol, color)
                            .deleteDisabled(widget.code == 6 && !layout.wrappedValue.canEditClocks)
                    }
                }
                .onMove { indices, target in
                    layout.wrappedValue.widgets.move(fromOffsets: indices, toOffset: target)
                }
                .onDelete { indices in layout.wrappedValue.widgets.remove(atOffsets: indices) }
            } header: {
                Text("Widget Order")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        "Use Edit to reorder or remove widgets. ReiNeo updates world clocks. Other widgets use data available on the glasses."
                    )
                    if !layout.wrappedValue.canEditClocks {
                        Text("These glasses use a different city list. Existing clocks will be kept.")
                    }
                }
            }
            if busy { ProgressView(saving ? "Checking your changes…" : "Reading dashboard…") }
        }
        .disabled(busy)
    }

    private func addWidget(_ current: DashboardLayout) -> some View {
        Menu {
            ForEach(1...9, id: \.self) { code in
                let widget = DashboardWidget(code: code)
                let (label, symbol, _) = widget.appearance
                if code == 6 {
                    Button(label, systemImage: symbol) { selectingCity = true }
                        .disabled(!current.canEditClocks)
                } else if !current.widgets.contains(where: { $0.code == code }) {
                    Button(label, systemImage: symbol) { draft?.widgets.append(widget) }
                }
            }
        } label: {
            Label("Add Widget", systemImage: "plus")
        }
        .accessibilityIdentifier("add-widget")
    }
}

private struct CityTime: View {
    let zone: TimeZone
    var body: some View {
        TimelineView(.everyMinute) { context in
            Text(context.date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: zone)))
                .monospacedDigit()
        }
    }
}

private struct ClockCities: View {
    let current: Set<String>
    let add: (String) -> Void
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private static let cities = TimeZone.knownTimeZoneIdentifiers.sorted {
        DashboardWidget.city($0).localizedStandardCompare(DashboardWidget.city($1)) == .orderedAscending
    }

    private var results: [String] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty
            ? Self.cities
            : Self.cities.filter {
                $0.localizedStandardContains(text) || DashboardWidget.city($0).localizedStandardContains(text)
            }
    }

    var body: some View {
        NavigationStack {
            List(results, id: \.self) { id in
                Button {
                    add(id)
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(DashboardWidget.city(id)).foregroundStyle(.primary)
                            Text(id).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if current.contains(id) {
                            Image(systemName: "checkmark")
                        } else if let zone = TimeZone(identifier: id) {
                            CityTime(zone: zone).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("zone-\(id)")
                .disabled(current.contains(id))
            }
            .overlay {
                if results.isEmpty { ContentUnavailableView.search(text: query) }
            }
            .searchable(text: $query, prompt: "City or time zone")
            .navigationTitle("Add a Clock")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

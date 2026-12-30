import ReiNeoKit
import SwiftUI

struct AppItem: Identifiable {
    let id: CompanionApp
    let name: String
    let icon: String
    let color: Color

    init(_ app: CompanionApp) {
        id = app
        (name, icon, color) =
            switch app {
            case .recordings: ("Recordings", "waveform", .red)
            case .translation: ("Live Translation", "translate", .blue)
            case .captions: ("Live Captions", "captions.bubble.fill", .teal)
            case .answers: ("Conversation Assist", "bubble.left.and.bubble.right.fill", .indigo)
            case .assistant: ("AI Assistant", "sparkles", .purple)
            case .rewind: ("Live Rewind", "gobackward", .teal)
            case .history: ("History", "clock.arrow.circlepath", .indigo)
            case .toDos: ("To-Dos", "checklist", .blue)
            case .schedule: ("Schedule", "calendar", .red)
            case .navigation: ("Navigation", "location.fill", .green)
            case .teleprompter: ("Teleprompter", "text.alignleft", .orange)
            case .lifeLog: ("Life Log", "clock.arrow.circlepath", .mint)
            case .focus: ("Focus", "moon.fill", .indigo)
            case .muse: ("Muse", "bubble.left.fill", .purple)
            case .other(let package):
                (package.split(separator: ".").last.map(String.init) ?? package, "app.fill", .secondary)
            }
    }

    func activity(in state: GlassesState) -> String? {
        switch id {
        case .translation, .captions:
            guard let live = state.speech.translation, live.settings.captionsOnly == (id == .captions) else {
                return nil
            }
            return live.label
        case .assistant: return state.speech.assistant?.phase.label
        case .answers: return state.answers.phase == .idle ? nil : state.answers.phase.title
        case .recordings: return state.recording.phase == .idle ? nil : state.recording.phase.title
        case .rewind: return state.rewind.phase == .idle ? nil : state.rewind.phase.title
        case .lifeLog: return state.lifeLog.phase == .idle ? nil : state.lifeLog.phase.title
        case .teleprompter: return state.prompt.script?.title
        case .navigation: return state.navigation.route.map { "\($0.name) · \(state.navigation.summary)" }
        case .muse: return state.muse.openStreams > 0 || state.muse.voice != .idle ? state.muse.summary : nil
        default: return nil
        }
    }

    @ViewBuilder var destination: some View {
        switch id {
        case .recordings: RecordingsView()
        case .lifeLog: LifeLogView()
        case .answers: AnswersView()
        case .assistant: AssistantView()
        case .rewind: RewindView()
        case .history: HistoryView()
        case .toDos: ToDoView()
        case .schedule: ScheduleView()
        case .translation: TranslationView()
        case .captions: TranslationView(captionsOnly: true)
        case .teleprompter: ScriptsView()
        case .navigation: WalksView()
        case .muse: MuseView()
        case .focus: FocusView()
        case .other:
            List {
                Section {
                    Label(name, systemImage: icon).foregroundStyle(color)
                } footer: {
                    Text("Open \(name) on your glasses.")
                }
            }.navigationTitle(name)
        }
    }
}

extension GlassesModel {
    var apps: [AppItem] { state.companionApps.map(AppItem.init) }
    var runningApps: [AppItem] { apps.filter { $0.activity(in: state) != nil } }
}

enum LauncherSheet: Identifiable {
    case customize, script, toDo, events
    var id: Self { self }
}

struct AppsView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .headline) private var twoColumnWidth: CGFloat = 350
    @State private var sheet: LauncherSheet?

    var body: some View {
        GeometryReader { bounds in
            grid(columns: textSize < .xxLarge && bounds.size.width >= twoColumnWidth ? 2 : 1)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Apps")
        .navigationDestination(for: CompanionApp.self) { AppItem($0).destination }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    LauncherShortcutsView()
                } label: {
                    Label("App Shortcuts", systemImage: "square.stack.3d.up")
                }
                .disabled(!model.connected)
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    MotionView()
                } label: {
                    Label("Crown Shortcuts", systemImage: "digitalcrown.horizontal.press.fill")
                }
                .disabled(!model.connected)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Customize", systemImage: "slider.horizontal.3") { sheet = .customize }
                    .disabled(!model.connected || model.info.apps.isEmpty)
            }
        }
        .sheet(item: $sheet) { destination in
            switch destination {
            case .customize: CustomizeLauncher(packages: model.info.apps, last: model.state.lastLauncherRequest)
            case .script:
                NavigationStack { ScriptsView(choosing: true) }
                    .presentationDetents([.medium, .large])
            case .toDo: ToDoView.Editor(draft: ToDoDraft())
            case .events: SelectEvents(current: model.state.schedule.items)
            }
        }
    }

    private func grid(columns: Int) -> some View {
        let running = model.runningApps
        let runningIDs = running.map(\.id)
        let remaining = model.apps.filter { !runningIDs.contains($0.id) }
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 14) {
                    if !model.connected {
                        Label("Connect your glasses to use live features.", systemImage: "eyeglasses")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if model.info.apps.isEmpty {
                        HStack {
                            Text("Waiting for apps from your glasses.").foregroundStyle(.secondary)
                            Spacer()
                            RefreshButton()
                        }
                        .font(.subheadline)
                    }
                    if model.state.speech.issue != nil {
                        SpeechIssue()
                    }
                    ForEach(running) { app in
                        if app.id.controls(in: model.state) != nil {
                            RunningAppCard(app: app).id(app.id)
                        } else {
                            LauncherCard(app: app) { sheet = $0 }.id(app.id)
                        }
                    }
                    Grid(horizontalSpacing: 14, verticalSpacing: 14) {
                        ForEach(Array(stride(from: 0, to: remaining.count, by: columns)), id: \.self) { index in
                            GridRow {
                                ForEach(remaining[index...].prefix(columns)) { app in
                                    LauncherCard(app: app) { sheet = $0 }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }
            .refreshable { if model.connected { await model.runtime.refresh() } }
            .onChange(of: runningIDs) { previous, current in
                if let active = current.first(where: { !previous.contains($0) }) ?? current.first {
                    proxy.scrollTo(active, anchor: .top)
                }
            }
        }
    }
}

private struct LauncherShortcutsView: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        Group {
            if model.connected {
                switch model.state.launcherShortcuts {
                case .idle, .reading:
                    ProgressView("Reading Shortcuts…")
                case .available(let shortcuts) where shortcuts.isEmpty:
                    ContentUnavailableView(
                        "No App Shortcuts", systemImage: "square.stack.3d.up",
                        description: Text("Your glasses have no shortcuts beyond the built-in apps."))
                case .available(let shortcuts):
                    List {
                        Section("On Your Glasses") {
                            ForEach(shortcuts) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: item.name)
                                    if item.name != item.id {
                                        Text(verbatim: item.id).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                case .failed(let reason):
                    ContentUnavailableView {
                        Label("Couldn’t Read Shortcuts", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(reason)
                    } actions: {
                        Button("Try Again", action: refresh).buttonStyle(.glass)
                    }
                }
            } else {
                ContentUnavailableView("Glasses Disconnected", systemImage: "eyeglasses")
            }
        }
        .navigationTitle("App Shortcuts")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: model.connected) {
            if model.connected { await model.runtime.readLauncherShortcuts() }
        }
        .toolbar {
            if model.connected, case .available = model.state.launcherShortcuts {
                Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
            }
        }
    }

    private func refresh() {
        Task { await model.runtime.readLauncherShortcuts() }
    }
}

private struct CustomizeLauncher: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let packages: [String]
    @State private var selection: Set<String>
    @State private var confirm = false

    init(packages: [String], last: [String]?) {
        self.packages = packages
        _selection = State(initialValue: Set(last ?? packages))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(packages, id: \.self) { package in
                        let app = AppItem(CompanionApp(package: package))
                        Toggle(
                            isOn: Binding(
                                get: { selection.contains(package) },
                                set: { visible in
                                    if visible { selection.insert(package) } else { selection.remove(package) }
                                })
                        ) { RowLabel(app.name, app.icon, app.color) }
                    }
                } header: {
                    Text("Show on Glasses")
                } footer: {
                    Text(
                        "Glasses report installed apps, including hidden ones. Applying this selection replaces the entire visible list. Check the result on your glasses."
                    )
                }
            }
            .navigationTitle("Customize Apps")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply", systemImage: "checkmark") { confirm = true }
                        .disabled(selection.isEmpty || !model.connected || packages != model.info.apps)
                }
            }
            .confirmationDialog(
                "Show \(selection.count) of \(packages.count) apps on your glasses?",
                isPresented: $confirm, titleVisibility: .visible
            ) {
                Button("Apply Selection") {
                    let chosen = selection
                    Task { await model.runtime.showApps(chosen) }
                    dismiss()
                }
            }
        }
    }
}

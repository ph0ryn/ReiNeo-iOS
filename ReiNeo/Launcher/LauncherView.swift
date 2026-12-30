import ReiNeoKit
import SwiftUI

struct GlassesApp: Identifiable {
    let id: String
    let key: String
    let name: String
    let icon: String
    let color: Color

    init(_ package: String) {
        id = package
        key = package.split(separator: ".").last.map(String.init) ?? package
        (name, icon, color) =
            switch key {
            case "recorder": ("Recording", "waveform", .red)
            case "translation": ("Translation", "translate", .blue)
            case "aiSubtitle": ("Live Captions", "captions.bubble.fill", .teal)
            case "conversationAssist": ("Conversation Assist", "bubble.left.and.bubble.right.fill", .indigo)
            case "todo": ("To-Dos", "checklist", .blue)
            case "calendar": ("Schedule", "calendar", .red)
            case "navigation": ("Navigation", "location.fill", .green)
            case "prompter": ("Teleprompter", "text.alignleft", .orange)
            case "ai_memory": ("Life Log", "clock.arrow.circlepath", .mint)
            case "focusmode": ("Focus", "moon.fill", .indigo)
            case "musechat": ("Muse", "bubble.left.fill", .purple)
            default: (key, "app.fill", .secondary)
            }
    }

    func controls(in state: GlassesState) -> SessionControls? {
        switch key {
        case "recorder": state.recordingControls
        case "translation", "aiSubtitle": state.translationControls(captionsOnly: key == "aiSubtitle")
        case "conversationAssist": state.answerControls
        case "prompter": state.scriptControls()
        default: nil
        }
    }

    func isRunning(in state: GlassesState) -> Bool {
        switch controls(in: state) {
        case .pauseAndEnd, .resumeAndEnd, .endOnly, .ending: true
        case .start, .blocked, .busy, nil: false
        }
    }

    func startPermission(in state: GlassesState) -> Bool? {
        switch key {
        case "recorder": state.recording.allowFromGlasses
        case "translation": state.speech.preferences.allowTranslation
        case "aiSubtitle": state.speech.preferences.allowCaptions
        case "conversationAssist": state.answers.permitted
        case "musechat": state.muse.voiceAllowed
        default: nil
        }
    }

    @ViewBuilder var destination: some View {
        switch key {
        case "recorder": RecordingsView()
        case "ai_memory": LifeLogView()
        case "conversationAssist": AnswersView()
        case "todo": ToDoView()
        case "calendar": ScheduleView()
        case "translation": TranslationView()
        case "aiSubtitle": TranslationView(captionsOnly: true)
        case "prompter": ScriptsView()
        case "navigation": WalksView()
        case "musechat": MuseView()
        case "focusmode": FocusView()
        default:
            List {
                Section {
                    Label(name, systemImage: icon).foregroundStyle(color)
                } footer: {
                    Text("Open \(name) from the launcher on your glasses.")
                }
                NavigationLink("Crown Shortcuts") { MotionView() }
            }.navigationTitle(name)
        }
    }
}

enum LauncherSheet: Identifiable {
    case customize, script, toDo, events
    var id: Self { self }
}

struct GlassesStartPermissions: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        let apps = model.info.apps.map(GlassesApp.init).filter { $0.startPermission(in: model.state) != nil }
        if !apps.isEmpty {
            Section {
                ForEach(apps) { app in
                    NavigationLink {
                        app.destination
                    } label: {
                        LabeledContent(
                            app.key == "musechat" ? "Muse Voice Input" : app.name,
                            value: app.startPermission(in: model.state) == true ? "Allowed" : "Off")
                    }
                    .accessibilityIdentifier("glasses-start-\(app.key)")
                }
            } header: {
                Text("Start from Glasses")
            } footer: {
                Text("Choose an app to review its permission. Assigning a crown shortcut doesn’t grant access.")
            }
        }
    }
}

struct LauncherView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var sheet: LauncherSheet?

    var body: some View {
        let apps = model.info.apps.map(GlassesApp.init)
        Group {
            if !model.connected {
                ContentUnavailableView(
                    "Connect Your Glasses", systemImage: "square.grid.2x2",
                    description: Text("Open the Glasses tab to connect and see your installed apps."))
            } else if apps.isEmpty {
                ContentUnavailableView {
                    Label("Waiting for Apps", systemImage: "square.grid.2x2")
                } description: {
                    Text("The glasses haven’t shared their app list yet.")
                } actions: {
                    Button("Refresh") { Task { await model.runtime.refresh() } }.buttonStyle(.glass)
                }
            } else {
                grid(apps)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Launcher")
        .navigationDestination(for: String.self) { package in GlassesApp(package).destination }
        .toolbar {
            if model.connected {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        LauncherShortcutsView()
                    } label: {
                        Label("App Shortcuts", systemImage: "square.stack.3d.up")
                    }
                }
            }
            if model.connected && !apps.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        MotionView(showAppPermissions: true)
                    } label: {
                        Label("Crown Shortcuts", systemImage: "digitalcrown.horizontal.press.fill")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Customize", systemImage: "slider.horizontal.3") { sheet = .customize }
                }
            }
        }
        .sheet(item: $sheet) { destination in
            switch destination {
            case .customize: CustomizeLauncher(apps: apps, last: model.state.lastLauncherRequest)
            case .script:
                NavigationStack { ScriptsView(choosing: true) }
                    .presentationDetents([.medium, .large])
            case .toDo: ToDoView.Editor(draft: ToDoDraft())
            case .events: SelectEvents(current: model.state.schedule.items)
            }
        }
    }

    private func grid(_ apps: [GlassesApp]) -> some View {
        let running = apps.filter { $0.isRunning(in: model.state) }
        let runningIDs = running.map(\.id)
        let remaining = apps.filter { !runningIDs.contains($0.id) }
        let columns = textSize >= .xxLarge ? 1 : 2
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 14) {
                    if model.state.speech.issue != nil {
                        SpeechIssue()
                    }
                    ForEach(running) { app in
                        RunningAppCard(app: app).id(app.id)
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
            .refreshable { await model.runtime.refresh() }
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
    let apps: [GlassesApp]
    @State private var selection: Set<String>
    @State private var confirm = false

    init(apps: [GlassesApp], last: [String]?) {
        self.apps = apps
        _selection = State(initialValue: Set(last ?? apps.map(\.id)))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(apps) { app in
                        Toggle(
                            isOn: Binding(
                                get: { selection.contains(app.id) },
                                set: { visible in
                                    if visible { selection.insert(app.id) } else { selection.remove(app.id) }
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
            .navigationTitle("Customize Launcher")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply", systemImage: "checkmark") { confirm = true }
                        .disabled(selection.isEmpty || !model.connected || apps.map(\.id) != model.info.apps)
                }
            }
            .confirmationDialog(
                "Show \(selection.count) of \(apps.count) apps on your glasses?",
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

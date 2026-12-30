import ReiNeoKit
import SwiftUI

struct GlassesApp: Identifiable {
    let id: String
    let name: String
    let icon: String
    let color: Color

    var key: String { id.split(separator: ".").last.map(String.init) ?? id }

    init(_ package: String) {
        id = package
        let code = package.split(separator: ".").last.map(String.init) ?? package
        (name, icon, color) =
            switch code {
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
            default: (code, "app.fill", .secondary)
            }
    }
}

struct LauncherView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var customizing = false
    private var apps: [GlassesApp] { model.info.apps.map(GlassesApp.init) }

    var body: some View {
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
                ScrollView {
                    LazyVGrid(
                        columns: Array(
                            repeating: GridItem(.flexible(), spacing: 14),
                            count: textSize.isAccessibilitySize ? 1 : 2), spacing: 14
                    ) {
                        ForEach(apps) { app in
                            NavigationLink {
                                destination(app)
                            } label: {
                                VStack(alignment: .leading, spacing: 20) {
                                    HStack {
                                        Image(systemName: app.icon)
                                            .font(.title2.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .frame(width: 48, height: 48)
                                            .background(
                                                app.color.gradient,
                                                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            )
                                            .accessibilityHidden(true)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.footnote.bold())
                                            .foregroundStyle(.tertiary)
                                    }
                                    Text(app.name)
                                        .font(.headline)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .multilineTextAlignment(.leading)
                                        .lineLimit(2, reservesSpace: !textSize.isAccessibilitySize)
                                }
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    Color(uiColor: .secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                }
                .refreshable { await model.runtime.refresh() }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Launcher")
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
                    Button("Customize", systemImage: "slider.horizontal.3") { customizing = true }
                }
            }
        }
        .sheet(isPresented: $customizing) {
            CustomizeLauncher(apps: apps, last: model.state.lastLauncherRequest)
        }
    }

    @ViewBuilder private func destination(_ app: GlassesApp) -> some View {
        switch app.key {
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
                    Label(app.name, systemImage: app.icon).foregroundStyle(app.color)
                } footer: {
                    Text("Open \(app.name) from the launcher on your glasses.")
                }
                NavigationLink("Crown Shortcuts") { MotionView() }
            }.navigationTitle(app.name)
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

import ReiNeoKit
import SwiftUI

@Observable
final class GlassesModel {
    let runtime: GlassesRuntime
    let setup: GlassesSetup
    private(set) var state = GlassesState()

    init(runtime: GlassesRuntime, setup: GlassesSetup) {
        self.runtime = runtime
        self.setup = setup
    }

    func observe() async {
        for await next in await runtime.updates() {
            guard !Task.isCancelled else { return }
            state = next
        }
    }

    var info: GlassesInfo { state.info }
    var connected: Bool { state.connection.ready }
    var canEdit: Bool { connected && state.pendingChange == nil }
    var needsSelection: Bool {
        guard case .disconnected = state.connection else { return false }
        return state.systemSetup.requiresSelection
    }

    var showingNearby = false

    func findGlasses() {
        if setup.canBrowseAuthorized && state.systemSetup != .authorizationRequired {
            showingNearby = true
        } else {
            setup.find()
        }
    }

    func apply(_ change: DeviceChange) {
        Task { await runtime.change(change) }
    }
}

struct RootView: View {
    private var activeSetup: SystemSetup? {
        scene == .active ? model.state.systemSetup : nil
    }

    @State private var model: GlassesModel
    @Environment(\.scenePhase) private var scene

    init(runtime: GlassesRuntime, setup: GlassesSetup) {
        _model = State(initialValue: GlassesModel(runtime: runtime, setup: setup))
    }

    var body: some View {
        @Bindable var model = model
        TabView {
            Tab("Glasses", systemImage: "eyeglasses") {
                NavigationStack { GlassesView() }
            }
            Tab("Apps", systemImage: "square.grid.2x2.fill") {
                NavigationStack { AppsView() }
            }
            Tab("Settings", systemImage: "gearshape.fill") {
                NavigationStack { SettingsView() }
            }
        }
        .task { await model.observe() }
        .onChange(of: model.state.firmwareUpdate.protectsConnection) { _, updating in
            UIApplication.shared.isIdleTimerDisabled = updating
        }
        .onChange(of: activeSetup, initial: true) { _, setup in
            if let setup { model.setup.activateIfNeeded(setup) }
        }
        .sheet(isPresented: $model.showingNearby, onDismiss: { Task { await model.runtime.stopSearching() } }) {
            NearbyView()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .environment(model)
        .alert(
            "Choose Glasses",
            isPresented: Binding(
                get: { !model.setup.approvedChoices.isEmpty },
                set: { if !$0 { model.setup.approvedChoices = [] } })
        ) {
            ForEach(model.setup.approvedChoices, id: \.id) { item in
                Button(item.name) { model.setup.resume(item.id) }
            }
            Button("Find Other Glasses") { model.setup.findOtherGlasses() }
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            "Glasses Setup",
            isPresented: Binding(get: { model.setup.issue != nil }, set: { if !$0 { model.setup.issue = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.setup.issue ?? "")
        }
        .alert(
            "Start Walking Directions?",
            isPresented: Binding(get: { model.state.navigation.conflict != nil }, set: { _ in }),
            presenting: model.state.navigation.id
        ) { id in
            Button("Cancel", role: .cancel) { Task { await model.runtime.confirmWalk(false, id: id) } }
            Button("End Activity & Start", role: .destructive) {
                Task { await model.runtime.confirmWalk(true, id: id) }
            }
        } message: { _ in
            Text(
                "Starting navigation will end \(model.state.navigation.conflict ?? "the current activity") on your glasses."
            )
        }
        .alert(
            "Start Conversation Assist?",
            isPresented: Binding(get: { model.state.answers.confirmation != nil }, set: { _ in }),
            presenting: model.state.answers.confirmation
        ) { confirmation in
            Button("Cancel", role: .cancel) {
                Task { await model.runtime.confirmAnswers(false, id: confirmation.id) }
            }
            Button(confirmation.replacesTranslation ? "End Current Session & Start" : "Start") {
                Task { await model.runtime.confirmAnswers(true, id: confirmation.id) }
            }
        } message: { confirmation in
            if confirmation.replacesTranslation {
                Text(
                    "This will end the current captions or translation and any question using its audio. Conversation Assist will send audio from your glasses to RayNeo."
                )
            } else {
                Text("Your glasses need confirmation. Conversation Assist will send audio to RayNeo.")
            }
        }
        .safeAreaInset(edge: .top) {
            if let issue = model.state.issue {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    Text(issue).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Dismiss", systemImage: "xmark") {
                        Task { await model.runtime.dismissIssue() }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .frame(minWidth: 34, minHeight: 44)
                }
                .padding(.horizontal, 16).padding(.vertical, 4)
                .glassEffect(.regular, in: .rect(cornerRadius: 24))
                .padding(.horizontal)
            }
        }
    }
}

struct RowLabel: View {
    let title: String
    let icon: String
    let color: Color

    init(_ title: String, _ icon: String, _ color: Color) {
        self.title = title
        self.icon = icon
        self.color = color
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: icon)
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

extension View {
    func startButtonStyle(enabled: Bool) -> some View {
        Group {
            if enabled {
                buttonStyle(.glassProminent)
            } else {
                buttonStyle(.glass).foregroundStyle(.secondary)
            }
        }
        .controlSize(.large)
        .disabled(!enabled)
    }
}

struct RefreshButton: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        Button("Refresh", systemImage: "arrow.clockwise") {
            Task { await model.runtime.refresh() }
        }
        .disabled(!model.canEdit)
    }
}

func languageName(_ code: String) -> String {
    Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
}

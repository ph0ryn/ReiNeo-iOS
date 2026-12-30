import ReiNeoKit
import SwiftUI

struct GlassesView: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        Group {
            if let name = model.state.connection.name {
                dashboard(name)
            } else {
                PairingIntro(find: model.findGlasses)
                    .disabled(model.setup.showing)
            }
        }
        .disabled(model.state.systemSetup.waitingForPicker)
        .navigationTitle("Glasses")
        .toolbar {
            if model.connected {
                ToolbarItem(placement: .topBarTrailing) { RefreshButton() }
            }
        }
    }

    private func dashboard(_ name: String) -> some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(name).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                            status
                        }
                        Spacer()
                        if !model.connected {
                            switch model.state.connection {
                            case .connecting, .authenticating: ProgressView()
                            default: EmptyView()
                            }
                        }
                    }
                    if model.connected {
                        BatteryView()
                    } else if model.needsSelection {
                        SelectGlassesButton()
                            .buttonStyle(.glassProminent)
                            .disabled(model.setup.showing)
                    } else {
                        switch model.state.connection {
                        case .waiting, .disconnected:
                            if case .waiting = model.state.connection {
                                Text(
                                    "Open the temples and bring your glasses near this iPhone. ReiNeo will keep trying in the background."
                                )
                                .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Button("Reconnect", systemImage: "arrow.clockwise") {
                                Task { await model.runtime.reconnect() }
                            }
                            .buttonStyle(.glassProminent)
                        default: EmptyView()
                        }
                    }
                }
                .padding(.vertical, 10)
                NavigationLink {
                    ConnectionView()
                } label: {
                    Label("Connection Details", systemImage: "antenna.radiowaves.left.and.right")
                }
            }
            if let route = model.state.navigation.route {
                NavigationLink {
                    WalkDetail(route: route)
                } label: {
                    WalkLabel(route: route)
                }
            }
            if model.state.answers.phase != .idle {
                NavigationLink {
                    AnswersView()
                } label: {
                    LabeledContent {
                        Text(model.state.answers.phase.title)
                    } label: {
                        RowLabel("Conversation Assist", "bubble.left.and.bubble.right.fill", .indigo)
                    }
                }
            }
            if model.connected {
                SpeechActivity()
                if model.state.muse.openStreams > 0 || model.state.muse.voice != .idle {
                    NavigationLink {
                        MuseView()
                    } label: {
                        LabeledContent {
                            Text(model.state.muse.summary)
                        } label: {
                            RowLabel("Muse", "bubble.left.fill", .purple)
                        }
                    }
                }
                if model.state.rewind.phase != .idle {
                    NavigationLink {
                        RewindView()
                    } label: {
                        LabeledContent {
                            Text(model.state.rewind.phase.title)
                        } label: {
                            RowLabel("Live Rewind", "gobackward", .teal)
                        }
                    }
                }
                if model.state.lifeLog.phase != .idle {
                    NavigationLink {
                        LifeLogView()
                    } label: {
                        LabeledContent {
                            Text(model.state.lifeLog.phase.title)
                        } label: {
                            RowLabel("Life Log", "clock.arrow.circlepath", .mint)
                        }
                    }
                }
                if model.state.recording.phase != .idle {
                    NavigationLink {
                        RecordingsView()
                    } label: {
                        LabeledContent {
                            Text(model.state.recording.phase.title)
                        } label: {
                            RowLabel("Recorder", "waveform", .red)
                        }
                    }
                }
                if let script = model.state.prompt.script {
                    NavigationLink {
                        ScriptView(script: script)
                    } label: {
                        RowLabel(script.title, "text.alignleft", .orange)
                    }
                }
                Section {
                    NavigationLink {
                        DisplayView()
                    } label: {
                        LabeledContent {
                            if let level = model.info.brightness {
                                Text(model.info.automatic == true ? "Auto · \(level)" : "\(level)")
                            }
                        } label: {
                            RowLabel("Brightness", "sun.max.fill", .orange)
                        }
                    }
                    FocusControl()
                    DashboardLink()
                }
            }
            Section {
                NavigationLink {
                    ToDoView()
                } label: {
                    RowLabel("To-Dos", "checklist", .blue)
                }
                .disabled(!model.connected)
                ScheduleLink()
                    .disabled(!model.connected)
                NavigationLink {
                    StorageView()
                } label: {
                    RowLabel("Storage & Logs", "internaldrive.fill", .indigo)
                }
            }
        }
        .refreshable { await model.runtime.refresh() }
    }

    private var status: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(model.connected ? Color.green : Color.secondary)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            switch model.state.connection {
            case .connected: Text("Connected")
            case .connecting: Text("Connecting automatically…")
            case .waiting: Text("Waiting for glasses")
            case .authenticating: Text("Verifying registration…")
            default:
                if case .verificationRequired = model.state.systemSetup {
                    Text("Ready to verify registration")
                } else if model.state.systemSetup == .authorizationRequired {
                    Text("Bluetooth approval needed")
                } else if model.needsSelection {
                    Text("Pairing incomplete")
                } else if model.state.retryAt != nil {
                    Text("Waiting to reconnect")
                } else {
                    Text("Disconnected")
                }
            }
        }
        .foregroundStyle(.secondary)
        .font(.subheadline)
    }
}

struct SelectGlassesButton: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        if case .verificationRequired(let peer) = model.state.systemSetup {
            Button("Finish Setup", systemImage: "checkmark.shield") { model.setup.resume(peer) }
                .accessibilityHint("Verify the registration of \(peer.name) with this iPhone.")
        } else {
            Button("Find Nearby Glasses", systemImage: "magnifyingglass", action: model.findGlasses)
        }
    }
}

private struct BatteryView: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let level = model.info.battery {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        percentage(level)
                        batteryStatus
                    }
                    VStack(alignment: .leading) {
                        percentage(level)
                        batteryStatus
                    }
                }
                ProgressView(value: Double(level), total: 100)
                    .tint(level <= 10 ? .red : level <= 20 ? .orange : .green)
                    .scaleEffect(x: 1, y: 1.6)
                    .accessibilityHidden(true)
                if let level = model.info.caseBattery {
                    LabeledContent("Charging Case", value: "\(level)%").font(.subheadline)
                }
            } else {
                ProgressView("Reading battery…")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func percentage(_ value: Int) -> some View {
        Text("\(value)%")
            .font(.system(.largeTitle, design: .rounded, weight: .semibold))
            .contentTransition(.numericText())
            .monospacedDigit()
    }

    @ViewBuilder private var batteryStatus: some View {
        Group {
            switch model.info.charging {
            case true: Label("Charging", systemImage: "bolt.fill")
            case false: Text("Not charging")
            default: Text("Battery")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

private struct PairingIntro: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let find: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                ZStack {
                    Circle().fill(.blue.opacity(0.12)).blur(radius: 24)
                    Image(systemName: "eyeglasses")
                        .font(.system(size: typeSize.isAccessibilitySize ? 54 : 84, weight: .medium))
                        .foregroundStyle(
                            .linearGradient(
                                colors: [.cyan, .blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing)
                        )
                }
                .accessibilityHidden(true)
                .frame(height: typeSize.isAccessibilitySize ? 74 : 154)
                VStack(spacing: 12) {
                    Text("Connect Your RayNeo iO")
                        .font(.title2.bold())
                    Text(
                        "Keep your glasses near this iPhone with Bluetooth on. A pulsing blue light means they’re ready to pair."
                    )
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.center)
                Button(action: find) {
                    Label("Find Nearby Glasses", systemImage: "magnifyingglass")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .padding(.top, 4)
                PairingHelpButton()
                Text("No sign-in required for pairing.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 30)
            .padding(.vertical, typeSize.isAccessibilitySize ? 16 : 36)
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }
}

struct NearbyView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene

    var body: some View {
        NavigationStack {
            List {
                if model.state.discovery != .idle {
                    Section {
                        ForEach(model.state.nearby) { peer in
                            Button {
                                Task { await model.runtime.pair(peer) }
                            } label: {
                                HStack {
                                    Label(peer.name, systemImage: "dot.radiowaves.left.and.right")
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }
                            }
                        }
                        if model.state.discovery == .scanning {
                            HStack(spacing: 12) {
                                ProgressView()
                                Text("Searching nearby…").foregroundStyle(.secondary)
                            }
                        } else {
                            if model.state.nearby.isEmpty {
                                Text("No glasses found. Check for a pulsing blue light and try again.")
                                    .foregroundStyle(.secondary)
                            }
                            Button("Search Again", systemImage: "arrow.clockwise") {
                                Task { await model.runtime.findGlasses() }
                            }
                            PairingHelpButton()
                        }
                    } footer: {
                        Text("Choose your glasses, then approve the Bluetooth pairing request if one appears.")
                    }
                } else if let issue = model.state.issue {
                    Text(issue)
                    Button("Search Again") { Task { await model.runtime.findGlasses() } }
                } else {
                    ProgressView("Connecting…")
                }
            }
            .navigationTitle("Nearby Glasses")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .task { await model.runtime.findGlasses() }
        .onChange(of: scene) {
            if scene == .background {
                Task { await model.runtime.stopSearching() }
                dismiss()
            }
        }
        .onChange(of: model.state.connection) {
            if case .connecting = model.state.connection { dismiss() }
            if model.connected { dismiss() }
        }
    }
}

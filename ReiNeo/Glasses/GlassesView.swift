import ReiNeoKit
import SwiftUI

private extension LiveAssistant.Phase {
    var label: String {
        switch self {
        case .connecting: "Connecting"
        case .reconnecting: "Reconnecting"
        case .listening: "Listening"
        case .thinking: "Thinking"
        case .responding: "Answering"
        case .complete: "Answered"
        }
    }
}

private extension RewindState.Phase {
    var activity: String? {
        switch self {
        case .idle: nil
        case .receiving: "Receiving audio"
        case .connecting: "Connecting…"
        case .transcribing: "Transcribing"
        }
    }
}

struct GlassesView: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        List {
            if let name = model.state.connection.name {
                Section { deviceCard(name) }
            } else {
                PairingIntro(find: model.findGlasses)
                    .disabled(model.setup.showing)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            let running = model.runningApps
            let assistant = model.state.speech.assistant
            let rewind = model.state.rewind
            let rewindActivity = rewind.phase.activity
            if !running.isEmpty || assistant != nil || rewindActivity != nil {
                Section("In Progress") {
                    ForEach(running) { app in
                        LabeledContent {
                            if let activity = app.activity(in: model.state) { Text(activity) }
                        } label: {
                            RowLabel(app.name, app.icon, app.color)
                        }
                    }
                    if let assistant { assistantActivity(assistant) }
                    if let rewindActivity {
                        activityRow(RowLabel("Live Rewind", "gobackward", .teal), value: rewindActivity)
                        if !rewind.text.isEmpty { Text(rewind.text).textSelection(.enabled) }
                        Button("Stop Live Rewind", role: .destructive) {
                            Task { await model.runtime.stopRewind() }
                        }
                    }
                }
            }
            if let issue = rewind.issue {
                Section("Live Rewind") {
                    Label {
                        Text(issue).font(.callout)
                    } icon: {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    }
                    Button("Dismiss") { Task { await model.runtime.dismissRewindIssue() } }
                }
            }
            if model.connected { SpeechIssue() }
            Section {
                NavigationLink {
                    ConnectionView()
                } label: {
                    RowLabel("Connection Details", "antenna.radiowaves.left.and.right", .blue)
                }
                .accessibilityIdentifier("connection")
                NavigationLink {
                    DashboardView()
                } label: {
                    RowLabel("Dashboard", "rectangle.grid.2x2.fill", .indigo)
                }
                .accessibilityIdentifier("dashboard")
                .disabled(!model.connected)
                NavigationLink {
                    FirmwareUpdateView()
                } label: {
                    LabeledContent {
                        switch model.state.firmwareUpdate.phase {
                        case .available: Text("Available")
                        case .transferring(let percent?): Text("\(percent)%").monospacedDigit()
                        case .installed: Text("Updated")
                        default:
                            if model.state.firmwareUpdate.busy { ProgressView() }
                        }
                    } label: {
                        RowLabel("Firmware Update", "arrow.down.circle.fill", .blue)
                    }
                }
                .accessibilityIdentifier("firmware-update")
                .disabled(!model.connected && !model.state.firmwareUpdate.busy)
                NavigationLink {
                    StorageView()
                } label: {
                    RowLabel("Storage & Logs", "internaldrive.fill", .indigo)
                }
                .accessibilityIdentifier("storage")
            }
        }
        .disabled(model.state.systemSetup.waitingForPicker || model.state.unlinking)
        .navigationTitle("Glasses")
        .toolbar {
            if model.connected {
                ToolbarItem(placement: .topBarTrailing) { RefreshButton() }
            }
        }
        .refreshable { if model.connected { await model.runtime.refresh() } }
    }

    private func activityRow(_ label: RowLabel, value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            LabeledContent { Text(value) } label: { label }
            VStack(alignment: .leading) {
                label
                Text(value).foregroundStyle(.secondary)
            }
        }
    }

    private func assistantActivity(_ assistant: LiveAssistant) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            activityRow(RowLabel("AI Assistant", "sparkles", .purple), value: assistant.phase.label)
            Button("Close Assistant", systemImage: "xmark", role: .destructive) {
                Task { await model.runtime.stopAssistant() }
            }
            .buttonStyle(.glass)
            if assistant.shared {
                Text("Closing the assistant keeps the other session running.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !assistant.question.isEmpty {
                Text(assistant.question).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if !assistant.answer.isEmpty {
                Text(assistant.answer).textSelection(.enabled)
            }
        }
    }

    private func deviceCard(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(name).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                    status
                }
                Spacer()
                if !model.connected {
                    switch model.state.connection {
                    case .connecting, .authenticating, .unlinking: ProgressView()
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
    }

    private var status: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(model.connected ? Color.green : Color.secondary)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            switch model.state.connection {
            case .connected: Text("Connected")
            case .connecting: Text("Connecting…")
            case .waiting: Text("Waiting for glasses")
            case .authenticating: Text("Verifying registration…")
            case .unlinking: Text("Unlinking glasses…")
            default:
                if case .verificationRequired = model.state.systemSetup {
                    Text("Ready to verify registration")
                } else if model.state.systemSetup == .authorizationRequired {
                    Text("Bluetooth approval needed")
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
            Button { model.setup.resume(peer.id) } label: {
                Label("Finish Setup", systemImage: "checkmark.shield")
            }
            .accessibilityHint("Verify the registration of \(peer.name) with this iPhone.")
        } else {
            Button(action: model.findGlasses) {
                Label("Find Nearby Glasses", systemImage: "magnifyingglass")
            }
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
                if let level = model.info.chargingCase.battery {
                    LabeledContent("Charging Case", value: "\(level)%").font(.subheadline)
                }
            } else if model.state.readingBattery {
                ProgressView("Reading battery…")
            } else {
                LabeledContent("Battery", value: "Not reported")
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
    let find: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().fill(.blue.opacity(0.12)).blur(radius: 24)
                Image(systemName: "eyeglasses")
                    .font(.system(size: 54, weight: .medium))
                    .foregroundStyle(
                        .linearGradient(
                            colors: [.cyan, .blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
            }
            .accessibilityHidden(true)
            .frame(height: 74)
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
                    .frame(maxWidth: .infinity)
            }
                .font(.headline)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .padding(.top, 4)
            PairingHelpButton()
                .buttonStyle(.borderless)
            Text("No sign-in required for pairing.")
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 16)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity)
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

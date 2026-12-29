import ReiNeoKit
import SwiftUI

extension LifeLogState.Phase {
    var title: String {
        switch self {
        case .idle: "Idle"
        case .connecting: "Connecting…"
        case .transcribing: "Transcribing"
        case .finishing: "Finishing…"
        }
    }
}

struct LifeLogView: View {
    @Environment(GlassesModel.self) private var model
    @State private var consent = false
    @State private var delay = 2
    @State private var day = Date()
    @State private var entries: [Conversation]?
    @State private var error: String?
    private var state: LifeLogState { model.state.lifeLog }
    private var canAllow: Bool { model.connected && model.state.account.email != nil }
    private var canEnable: Bool {
        canAllow && state.permitted && model.info.microphone == true && model.state.account.voice != nil
    }

    var body: some View {
        List {
            if state.phase != .idle {
                Section {
                    Label(state.phase.title, systemImage: "waveform")
                        .foregroundStyle(.mint)
                    if !state.text.isEmpty { Text(state.text).textSelection(.enabled) }
                    Button("End This Session", role: .destructive) {
                        Task { await model.runtime.stopLifeLog() }
                    }
                }
            }
            Section {
                Toggle(
                    "Allow Transcription",
                    isOn: Binding(
                        get: { state.permitted },
                        set: { enabled in
                            if enabled {
                                consent = true
                            } else {
                                Task { await model.runtime.allowLifeLog(false) }
                            }
                        })
                )
                .disabled(!state.permitted && !canAllow)
                .accessibilityIdentifier("life-log-permission")
                if model.state.account.email == nil {
                    NavigationLink("Sign In to RayNeo") { AccountView() }
                } else if model.state.account.voice == nil {
                    NavigationLink("Choose Voice Language") { VoiceLanguageView() }
                }
                if model.connected, model.info.microphone == false {
                    NavigationLink("Microphone & Voice Wake") { PrivacyView() }
                }
            } footer: {
                Text(
                    "With permission, sessions started from your glasses send audio to RayNeo for transcription. Confirmed text is saved on this iPhone."
                )
            }
            if model.connected, model.info.apps.contains(where: { $0.hasSuffix(".ai_memory") }) {
                deviceControls
            }
            if let issue = state.issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
            }
            Section("Journal") {
                DatePicker("Day", selection: $day, in: ...Date.now, displayedComponents: .date)
                if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button("Try Again") { Task { await load() } }
                } else if let entries {
                    let sessions = entries.filter { Calendar.current.isDate($0.startedAt, inSameDayAs: day) }
                    if sessions.isEmpty {
                        ContentUnavailableView(
                            "No Entries", systemImage: "calendar",
                            description: Text("No Life Log sessions were saved for this day."))
                    }
                    ForEach(sessions) { session in
                        NavigationLink {
                            ConversationView(session: session)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(session.startedAt, format: .dateTime.hour().minute())
                                    .font(.subheadline).foregroundStyle(.secondary)
                                Text(session.entries.first?.input ?? "").lineLimit(3)
                            }
                        }
                    }
                } else {
                    ProgressView()
                }
            }
        }
        .navigationTitle("Life Log")
        .alert("Allow Life Log on these glasses?", isPresented: $consent) {
            Button("Cancel", role: .cancel) {}
            Button("Allow Transcription") { Task { await model.runtime.allowLifeLog(true) } }
        } message: {
            Text(
                "Your glasses can start sending conversations to RayNeo even while this iPhone is locked. Get permission from everyone present. If Mac Link logging is enabled, audio is also sent to your Mac."
            )
        }
        .task(id: model.state.historyRevision) { await load() }
        .refreshable { await load() }
        .onAppear {
            delay = state.delay
            Task { await model.runtime.showLifeLog(true) }
        }
        .onDisappear { Task { await model.runtime.showLifeLog(false) } }
    }

    private var deviceControls: some View {
        Section {
            if let enabled = model.info.lifeLog {
                Toggle(
                    "Life Log on Glasses",
                    isOn: Binding(
                        get: { enabled }, set: setSwitch)
                )
                .disabled(!enabled && !canEnable)
            } else {
                LabeledContent("Life Log on Glasses", value: "Not reported")
                Button("Turn On") { setSwitch(true) }.disabled(!canEnable)
                Button("Turn Off") { setSwitch(false) }
            }
            if state.pending != nil { ProgressView("Waiting for glasses…") }
            if model.info.lifeLog != true && state.permitted {
                Stepper(value: $delay, in: 1...60) {
                    LabeledContent("Speech Delay", value: "\(delay) s")
                }
            }
        } header: {
            Text("On Your Glasses")
        } footer: {
            Text(
                "Turning Life Log on allows the glasses to request a session. Ending one session leaves this switch unchanged."
            )
        }
        .disabled(state.pending != nil)
    }

    private func setSwitch(_ value: Bool) {
        Task { await model.runtime.setLifeLog(value, delay: delay) }
    }

    private func load() async {
        do {
            let history = try await model.runtime.conversations()
            if Task.isCancelled { return }
            entries = history.filter { $0.kind == .lifeLog }
            error = nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

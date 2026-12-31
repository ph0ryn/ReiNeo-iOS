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
    @State private var delay = 2
    @State private var day = Date()
    @State private var entries: [Conversation]?
    @State private var error: String?
    private var state: LifeLogState { model.state.lifeLog }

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
                if model.state.account.email == nil {
                    NavigationLink("Sign In to RayNeo") { AccountView() }
                } else {
                    NavigationLink {
                        VoiceLanguageView()
                    } label: {
                        LabeledContent("Voice Language", value: model.state.account.voice.map(languageName) ?? "Choose")
                    }
                }
                if model.connected, model.info.microphone == false {
                    NavigationLink("Microphone & Voice Wake") { PrivacyView() }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        "When your glasses start a session, audio goes to RayNeo for transcription, even while this iPhone is locked. Journal saves the final text on this iPhone. Ask everyone before recording."
                    )
                    if model.state.mac.logs {
                        Text("Mac Link is recording audio in communication logs.").foregroundStyle(.orange)
                    }
                }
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
        .task(id: model.state.historyRevision) { await load() }
        .refreshable { await load() }
        .onAppear {
            delay = state.delay
            Task { await model.runtime.showLifeLog(true) }
        }
        .onDisappear { Task { await model.runtime.showLifeLog(false) } }
    }

    private var deviceControls: some View {
        let canEnable = model.state.lifeLogBlocker == nil
        return Section {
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
            if model.info.lifeLog != true {
                Stepper(value: $delay, in: 1...60) {
                    LabeledContent("Speech Delay", value: "\(delay) s")
                }
            }
        } header: {
            Text("On Your Glasses")
        } footer: {
            Text("Sessions start from your glasses. Ending a session leaves Life Log on.")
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

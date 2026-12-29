import ReiNeoKit
import SwiftUI

extension AnswersState.Phase {
    var title: String {
        switch self {
        case .idle: "Ready"
        case .confirming: "Waiting for approval"
        case .waitingForGlasses: "Waiting for glasses"
        case .connecting: "Connecting…"
        case .listening: "Listening"
        case .paused: "Paused"
        case .reconnecting: "Reconnecting…"
        case .checkingSession: "Checking conversation…"
        }
    }
}

struct AnswersView: View {
    @Environment(GlassesModel.self) private var model
    @State private var consent = false
    private var state: AnswersState { model.state.answers }
    private var signedIn: Bool { model.state.account.email != nil }

    var body: some View {
        Form {
            if state.phase == .idle {
                Section {
                    Button {
                        Task { await model.runtime.startAnswers() }
                    } label: {
                        Label("Start Conversation", systemImage: "bubble.left.and.bubble.right.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .buttonStyle(.glassProminent)
                    .accessibilityIdentifier("start-answers")
                    .disabled(reason != nil)
                } footer: {
                    if let reason { Text(reason) }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            } else {
                session
            }
            if let issue = state.issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
            }
            Section {
                NavigationLink {
                    List(AnswerSettings.languages.sorted { languageName($0) < languageName($1) }, id: \.self) {
                        code in
                        LanguageChoice(languageName(code), selected: state.settings.language == code) {
                            setting(\.language).wrappedValue = code
                        }
                    }
                    .navigationTitle("Spoken Language")
                } label: {
                    LabeledContent("Language", value: languageName(state.settings.language))
                }
                .accessibilityIdentifier("answers-language")
                Picker("Listen To", selection: setting(\.direction)) {
                    Text("Group").tag(AnswerSettings.Direction.around)
                    Text("In Front").tag(AnswerSettings.Direction.ahead)
                }
                Picker("Show Answers For", selection: setting(\.timeout)) {
                    ForEach(AnswerSettings.timeouts, id: \.self) { seconds in
                        Text("\(seconds) seconds").tag(seconds)
                    }
                }
            } header: {
                Text("Conversation")
            } footer: {
                Text("Choose Group for a conversation around you, or In Front for a person facing you.")
            }
            .disabled(![.idle, .listening, .paused].contains(state.phase))
            Section {
                Toggle(
                    "Allow Conversation Assist",
                    isOn: Binding(
                        get: { state.permitted },
                        set: { enabled in
                            if enabled { consent = true } else { Task { await model.runtime.allowAnswers(false) } }
                        })
                )
                .disabled(!state.permitted && (!model.connected || !signedIn))
                .accessibilityIdentifier("allow-answers")
                if !signedIn { NavigationLink("Sign In to RayNeo") { AccountView() } }
                if model.connected, model.info.microphone == false {
                    NavigationLink("Microphone & Voice Wake") { PrivacyView() }
                }
            } footer: {
                Text(
                    "When you start a conversation, ReiNeo sends audio from these glasses to RayNeo for suggested answers, even while iPhone is locked."
                )
            }
        }
        .navigationTitle("Conversation Assist")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Allow Conversation Assist?", isPresented: $consent) {
            Button("Cancel", role: .cancel) {}
            Button("Allow") { Task { await model.runtime.allowAnswers(true) } }
        } message: {
            Text(
                "Conversations started from these glasses or this iPhone send live audio to RayNeo. Make sure everyone agrees before you start."
            )
        }
    }

    private var reason: String? {
        if !signedIn { return "Sign in to RayNeo to get suggested answers." }
        if !model.connected { return "Connect your glasses to start a conversation." }
        if !state.permitted { return "Turn on Allow Conversation Assist." }
        if !model.info.supportsAnswers { return "Waiting for your glasses to confirm support." }
        if model.info.microphone != true { return "Allow access to the glasses microphone." }
        return nil
    }

    private func setting<T>(_ key: WritableKeyPath<AnswerSettings, T>) -> Binding<T> {
        Binding(
            get: { state.settings[keyPath: key] },
            set: { newValue in
                var updated = state.settings
                updated[keyPath: key] = newValue
                Task { await model.runtime.updateAnswers(updated) }
            })
    }

    private var session: some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                Label(state.phase.title, systemImage: state.phase == .paused ? "pause.circle.fill" : "waveform")
                    .font(.headline).foregroundStyle(.indigo)
                if !state.question.isEmpty { Text(state.question).font(.headline).textSelection(.enabled) }
                if !state.answer.isEmpty { Text(state.answer).textSelection(.enabled) }
                if state.phase == .checkingSession {
                    Text("ReiNeo will wait for the same conversation on your glasses.").foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    if state.phase == .paused {
                        Button("Resume", systemImage: "play.fill") { Task { await model.runtime.resumeAnswers() } }
                            .buttonStyle(.glassProminent)
                    } else if state.phase == .listening {
                        Button("Pause", systemImage: "pause.fill") { Task { await model.runtime.pauseAnswers() } }
                            .buttonStyle(.glass)
                    }
                    Button("End", systemImage: "stop.fill", role: .destructive) {
                        Task { await model.runtime.stopAnswers() }
                    }
                    .buttonStyle(.glassProminent).tint(.red)
                }
                .controlSize(.large)
            }.padding(.vertical, 8)
        }
    }
}

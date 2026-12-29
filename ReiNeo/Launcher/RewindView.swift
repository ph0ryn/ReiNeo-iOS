import ReiNeoKit
import SwiftUI

extension RewindState.Phase {
    var title: String {
        switch self {
        case .idle: "Idle"
        case .receiving: "Receiving audio"
        case .connecting: "Connecting…"
        case .transcribing: "Transcribing"
        }
    }
}

struct RewindView: View {
    @Environment(GlassesModel.self) private var model
    @State private var consent = false
    private var state: RewindState { model.state.rewind }
    private var signedIn: Bool { model.state.account.email != nil }
    private var supported: Bool { model.connected && model.info.supportsRewind }

    var body: some View {
        Form {
            if state.phase != .idle {
                Section {
                    Label(state.phase.title, systemImage: "gobackward").foregroundStyle(.teal)
                    if !state.text.isEmpty { Text(state.text).textSelection(.enabled) }
                    Button("Stop Live Rewind", role: .destructive) { Task { await model.runtime.stopRewind() } }
                }
            }
            Section {
                Toggle(
                    "Allow Live Rewind",
                    isOn: Binding(
                        get: { state.permitted },
                        set: { enabled in
                            if enabled { consent = true } else { Task { await model.runtime.allowRewind(false) } }
                        })
                )
                .disabled(!state.permitted && !(supported && signedIn))
                .accessibilityIdentifier("allow-rewind")
                if !signedIn { NavigationLink("Sign In to RayNeo") { AccountView() } }
                NavigationLink {
                    VoiceLanguageView()
                } label: {
                    LabeledContent(
                        "Voice Language", value: model.state.account.voice.map(languageName) ?? "Account")
                }
                if model.info.microphone == false {
                    NavigationLink("Microphone & Voice Wake") { PrivacyView() }
                }
            } footer: {
                Text(
                    "When you use Live Rewind on your glasses, ReiNeo sends recent audio to RayNeo and displays the transcript on your glasses. It won’t add the conversation to History."
                )
            }
            if let issue = state.issue {
                Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
            Section {
                if supported, let crown = model.info.crownWake {
                    if crown == 6 {
                        Label("Assigned to Crown Wake", systemImage: "checkmark.circle.fill").foregroundStyle(
                            .green)
                    } else {
                        Button("Assign to Crown Wake", systemImage: "digitalcrown.horizontal.press.fill") {
                            model.apply(.crownWake(6))
                        }.disabled(!model.canEdit)
                    }
                    NavigationLink("Crown & Gestures") { MotionView() }
                    if model.info.lifeLog == false { NavigationLink("Life Log") { LifeLogView() } }
                } else {
                    Label(
                        model.connected
                            ? "Waiting for Live Rewind support." : "Connect your glasses to set up Crown Wake.",
                        systemImage: "eyeglasses"
                    ).foregroundStyle(.secondary)
                }
            } header: {
                Text("On Your Glasses")
            } footer: {
                if model.info.lifeLog == false {
                    Text("Life Log is off. Your glasses may have no recent audio to rewind.")
                }
            }
        }
        .navigationTitle("Live Rewind")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Allow Live Rewind?", isPresented: $consent) {
            Button("Cancel", role: .cancel) {}
            Button("Allow") { Task { await model.runtime.allowRewind(true) } }
        } message: {
            Text(
                "Audio captured before you start Live Rewind will be sent to RayNeo for transcription, even while iPhone is locked. Make sure everyone agrees."
            )
        }
    }
}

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
                    "Live Rewind sends recent audio from your glasses to RayNeo even while iPhone is locked. The transcript appears on your glasses and isn’t saved in History."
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
    }
}

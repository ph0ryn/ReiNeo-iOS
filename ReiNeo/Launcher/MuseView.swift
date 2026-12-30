import ReiNeoKit
import SwiftUI

extension MuseState {
    var summary: String {
        if voice == .listening { return "Listening" }
        if voice == .transcribing { return "Transcribing" }
        if pairingMode == true { return "Pairing" }
        if online == false { return "Offline" }
        if openStreams > 0 { return "Relaying" }
        if ready { return "Ready" }
        return allowed ? "Allowed" : "Off"
    }

    fileprivate var service: String {
        switch status {
        case 0: "Stopped"
        case 1: "Starting"
        case 3: "Running"
        case 4: "Reconnecting"
        case .some(let code): "Status \(code)"
        case nil: "Unknown"
        }
    }
}

struct MuseLinkControl: View {
    @Environment(GlassesModel.self) private var model
    @State private var allowLink = false
    var compact = false

    var body: some View {
        let allowed = model.state.muse.allowed
        Toggle(
            compact ? "Link" : "Allow Muse Link",
            isOn: Binding(
                get: { allowed },
                set: { enabled in
                    if enabled { allowLink = true } else { Task { await model.runtime.allowMuse(false) } }
                })
        )
        .accessibilityLabel("Allow Muse Link")
        .accessibilityIdentifier("allow-muse")
        .disabled(!allowed && !(model.connected && model.info.supportsMuse))
        .alert("Allow Muse Link?", isPresented: $allowLink) {
            Button("Cancel", role: .cancel) {}
            Button("Allow") { Task { await model.runtime.allowMuse(true) } }
        } message: {
            Text(
                "These glasses can connect to api.muse.ai and hatch.metaaivm.com through this iPhone, including over cellular and while locked. Voice input has a separate switch."
            )
        }
    }
}

struct MuseView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.scenePhase) private var scene
    @State private var allowVoice = false
    @State private var enterToken = false

    private var muse: MuseState { model.state.muse }
    private var supported: Bool { model.connected && model.info.supportsMuse }
    private var linked: Bool { supported && muse.allowed }
    private var signedIn: Bool { model.state.account.email != nil }

    var body: some View {
        Form {
            Section {
                MuseLinkControl()
                if linked {
                    LabeledContent("Glasses Service", value: muse.service)
                    LabeledContent("iPhone Relay", value: muse.summary)
                } else if !supported {
                    Label(
                        model.connected ? "Waiting for Muse support." : "Connect your glasses to set up Muse.",
                        systemImage: "eyeglasses"
                    ).foregroundStyle(.secondary)
                }
            } footer: {
                Text(
                    "Use your iPhone’s internet connection for Muse on your glasses. To remove a paired device, disconnect it in the Muse app."
                )
            }
            if let issue = muse.issue { problem(issue) }
            if linked { pairing }
            voice
            Section {
                Text("[Muse SDK Terms](https://gadgets.muse.ai/sdk-terms)")
            }
        }
        .navigationTitle("Muse")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if linked {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                        .disabled(muse.pending != nil)
                }
            }
        }
        .onAppear { refresh() }
        .onChange(of: scene) { _, next in
            if next == .active { refresh() }
        }
        .onChange(of: linked) { _, connected in
            if !connected { enterToken = false }
        }
        .alert("Allow Muse Voice Input?", isPresented: $allowVoice) {
            Button("Cancel", role: .cancel) {}
            Button("Allow") { Task { await model.runtime.allowMuseVoice(true) } }
        } message: {
            Text(
                "When you speak in Muse, ReiNeo will send the glasses’ microphone audio to RayNeo for transcription, even while iPhone is locked. Make sure everyone agrees."
            )
        }
        .sheet(isPresented: $enterToken) { MuseTokenView(replacing: muse.tokenSaved == true) }
    }

    private var pairing: some View {
        Section {
            LabeledContent("SDK Token", value: muse.tokenSaved.map { $0 ? "Saved" : "Missing" } ?? "Unknown")
            if muse.pending == .token {
                Label("Waiting for glasses…", systemImage: "clock")
            } else if let saved = muse.tokenSaved {
                Button(saved ? "Replace SDK Token…" : "Enter SDK Token…") { enterToken = true }
                    .disabled(muse.pending != nil || muse.pairingMode == true)
            }
            LabeledContent("Muse App", value: muse.paired.map { $0 ? "Paired" : "Not Paired" } ?? "Unknown")
            if case .pairing(let pairing) = muse.pending {
                Label(pairing ? "Starting pairing…" : "Stopping pairing…", systemImage: "clock")
            } else if muse.pairingMode == true {
                Button("Stop Pairing", role: .destructive) {
                    Task { await model.runtime.setMusePairing(false) }
                }
            } else if muse.paired == false {
                Button("Start Pairing", systemImage: "dot.radiowaves.left.and.right") {
                    Task { await model.runtime.setMusePairing(true) }
                }
                .disabled(
                    muse.pending != nil || muse.tokenSaved != true || muse.pairingMode == nil
                        || muse.online == false)
            }
        } header: {
            Text("On Your Glasses")
        } footer: {
            if muse.pairingMode == true {
                Text(
                    "Open the Muse app. In Settings, go to Devices and add the MuseGadget device. Choose RayNeo Phone Network, then return here."
                )
            } else if muse.paired == true {
                Text("Open Muse on your glasses to read and send messages.")
            } else if muse.tokenSaved == nil || muse.paired == nil {
                Text("Refresh to check the token and pairing status on your glasses.")
            } else {
                Text("Save an SDK token on your glasses, then start pairing with the Muse app.")
            }
        }
    }

    private var voice: some View {
        Section {
            Toggle(
                "Allow Voice Input",
                isOn: Binding(
                    get: { muse.voiceAllowed },
                    set: { enabled in
                        if enabled { allowVoice = true } else { Task { await model.runtime.allowMuseVoice(false) } }
                    })
            )
            .disabled(!muse.voiceAllowed && !(linked && signedIn))
            .accessibilityIdentifier("muse-voice")
            if muse.voice != .idle {
                LabeledContent("Voice Input", value: muse.summary)
                Button("Cancel Voice Input", role: .destructive) { Task { await model.runtime.stopMuseVoice() } }
            }
            if !signedIn { NavigationLink("Sign In to RayNeo") { AccountView() } }
            NavigationLink {
                VoiceLanguageView()
            } label: {
                LabeledContent("Voice Language", value: model.state.account.voice.map(languageName) ?? "Account")
            }
            if model.info.microphone == false {
                NavigationLink("Microphone & Voice Wake") { PrivacyView() }
            }
            if let issue = muse.voiceIssue { problem(issue) }
        } header: {
            Text("Dictation")
        } footer: {
            Text("RayNeo transcribes speech for Muse. Turning off voice input keeps chat connected.")
        }
    }

    private func problem(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
    }

    private func refresh() {
        if linked { Task { await model.runtime.refreshMuse() } }
    }
}

private struct MuseTokenView: View {
    let replacing: Bool
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var token = ""
    @State private var confirm = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("SDK Token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                    Text("[Get an SDK Token](https://gadgets.muse.ai/settings/sdk-tokens)")
                } footer: {
                    Text("ReiNeo sends this token to your glasses. It doesn’t save a copy on your iPhone.")
                }
            }
            .navigationTitle("Muse SDK Token")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if replacing { confirm = true } else { save() }
                    }.disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert("Replace the token on your glasses?", isPresented: $confirm) {
                Button("Cancel", role: .cancel) {}
                Button("Replace", role: .destructive) { save() }
            }
            .onChange(of: scene) { _, value in
                if value == .background {
                    token = ""
                    confirm = false
                }
            }
        }
    }

    private func save() {
        let value = token
        token = ""
        dismiss()
        Task { await model.runtime.saveMuseToken(value) }
    }
}

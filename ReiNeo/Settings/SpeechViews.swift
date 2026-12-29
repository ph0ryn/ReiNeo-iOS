import ReiNeoKit
import SwiftUI

extension LiveTranslation.Phase {
    fileprivate var label: String {
        switch self {
        case .waitingForGlasses: "Waiting for Glasses"
        case .connecting: "Connecting"
        case .live: "Translating"
        case .paused: "Paused"
        case .unavailable: "Translation Unavailable"
        case .reconnecting: "Reconnecting"
        }
    }
}

extension LiveTranslation {
    fileprivate var label: String {
        if settings.captionsOnly {
            if phase == .live { return "Captioning" }
            if phase == .unavailable { return "Captions Unavailable" }
        }
        return phase.label
    }
}

extension LiveAssistant.Phase {
    fileprivate var label: String {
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

extension GlassesModel {
    fileprivate var canAllowSpeech: Bool { connected && state.account.email != nil }

    fileprivate func speechPreference<Value>(_ key: WritableKeyPath<SpeechPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { self.state.speech.preferences[keyPath: key] },
            set: { choice in
                var updated = self.state.speech.preferences
                updated[keyPath: key] = choice
                Task { await self.runtime.updateSpeech(updated) }
            })
    }
}

struct SpeechActivity: View {
    @Environment(GlassesModel.self) private var model
    var body: some View {
        let speech = model.state.speech
        if speech.translation != nil || speech.assistant != nil {
            Section("In Progress") {
                if let live = speech.translation {
                    NavigationLink {
                        TranslationView(captionsOnly: live.settings.captionsOnly)
                    } label: {
                        LabeledContent {
                            Text(live.label)
                        } label: {
                            if live.settings.captionsOnly {
                                RowLabel("Live Captions", "captions.bubble.fill", .teal)
                            } else {
                                RowLabel("Translation", "translate", .blue)
                            }
                        }
                    }
                }
                if let active = speech.assistant {
                    NavigationLink {
                        AssistantView()
                    } label: {
                        LabeledContent {
                            Text(active.phase.label)
                        } label: {
                            RowLabel("Assistant", "sparkles", .purple)
                        }
                    }
                }
            }
        }
        SpeechIssue()
    }
}

private struct SpeechIssue: View {
    @Environment(GlassesModel.self) private var model
    var body: some View {
        if let issue = model.state.speech.issue {
            Section {
                Label {
                    Text(issue).font(.callout)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                }
                Button("Dismiss") { Task { await model.runtime.dismissSpeechIssue() } }
            }
        }
    }
}

private struct SpeechLinks: View {
    @Environment(GlassesModel.self) private var model
    var body: some View {
        Section {
            if model.state.account.email == nil {
                NavigationLink("Sign In to RayNeo") { AccountView() }
            }
            if model.connected {
                NavigationLink("Microphone & Voice Wake") { PrivacyView() }
            }
            NavigationLink("History") { HistoryView() }
        }
    }
}

struct TranslationView: View {
    var captionsOnly = false
    @Environment(GlassesModel.self) private var model
    private var preferences: SpeechPreferences { model.state.speech.preferences }
    private var options: CaptionSettings { preferences.translation }

    var body: some View {
        Form {
            if let session = model.state.speech.translation {
                live(session)
            } else {
                Section {
                    Button {
                        Task { await model.runtime.startTranslation(captionsOnly: captionsOnly) }
                    } label: {
                        Label(captionsOnly ? "Start Captions" : "Start Translation", systemImage: "play.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier(captionsOnly ? "start-captions" : "start-translation")
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(!ready)
                } footer: {
                    if let reason { Text(reason) }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            SpeechIssue()
            if captionsOnly {
                Section {
                    NavigationLink {
                        VoiceLanguageView()
                    } label: {
                        LabeledContent(
                            "Voice Language", value: model.state.account.voice.map(languageName) ?? "Account")
                    }
                    Toggle("Show Interim Text", isOn: model.speechPreference(\.captionInterimText))
                        .accessibilityIdentifier("captions-interim-text")
                    pickup
                } footer: {
                    Text("Interim captions update as you speak. Turn this off to see only complete phrases.")
                }
            } else {
                Section {
                    languageRow(source: true)
                    languageRow(source: false)
                    Button("Swap Languages", systemImage: "arrow.up.arrow.down", action: swap)
                        .accessibilityIdentifier("swap-languages")
                } header: {
                    Text("Languages")
                }
                Section {
                    Toggle("Show Original Text", isOn: model.speechPreference(\.translation.bilingual))
                    Toggle("Show Interim Text", isOn: model.speechPreference(\.translation.interimText))
                        .accessibilityIdentifier("translation-interim-text")
                    pickup
                } footer: {
                    Text("Interim text can change as you speak. Only complete translations are saved.")
                }
            }
            Section {
                if captionsOnly {
                    Toggle("Allow Live Captions", isOn: model.speechPreference(\.allowCaptions))
                        .accessibilityIdentifier("allow-captions")
                        .disabled(!preferences.allowCaptions && !model.canAllowSpeech)
                } else {
                    Toggle("Allow Live Translation", isOn: model.speechPreference(\.allowTranslation))
                        .accessibilityIdentifier("allow-translation")
                        .disabled(!preferences.allowTranslation && !model.canAllowSpeech)
                }
                if let ready = model.state.speech.setup.isComplete(captionsOnly: captionsOnly) {
                    LabeledContent("Glasses Setup", value: ready ? "Complete" : "In Progress")
                }
            } footer: {
                Text(
                    captionsOnly
                        ? "When you start captions, ReiNeo sends live audio from your glasses to RayNeo, even when iPhone is locked. Confirmed captions are saved in History on this iPhone."
                        : "When you start translation, ReiNeo sends live audio from your glasses to RayNeo, even when iPhone is locked. Completed translations are saved in History on this iPhone."
                )
            }
            SpeechLinks()
        }
        .navigationTitle(captionsOnly ? "Live Captions" : "Live Translation")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var pickup: some View {
        Picker(
            "Sound Pickup",
            selection: model.speechPreference(captionsOnly ? \.captionDirection : \.translation.direction)
        ) {
            Text("All Around").tag(PickupDirection.around)
            Text("In Front").tag(PickupDirection.ahead)
        }
        .accessibilityIdentifier("sound-pickup")
    }

    private var ready: Bool { reason == nil }
    private var reason: String? {
        let title = captionsOnly ? "Live Captions" : "Live Translation"
        guard model.state.account.email != nil else { return "Sign in to RayNeo to use \(title)." }
        guard model.connected else { return "Connect your glasses to use \(title)." }
        if captionsOnly && model.state.account.voice == nil { return "Choose a voice language." }
        guard captionsOnly ? preferences.allowCaptions : preferences.allowTranslation else {
            return "Turn on Allow \(title) to get started."
        }
        guard model.info.supportsTranslation else { return "Waiting for \(title) support from your glasses." }
        guard model.info.microphone == true else { return "Allow access to the glasses microphone." }
        return nil
    }

    private func live(_ session: LiveTranslation) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                Label(session.label, systemImage: session.phase == .paused ? "pause.circle.fill" : "waveform")
                    .font(.headline).foregroundStyle(.blue)
                if session.settings.captionsOnly {
                    Text("Live Captions · \(languageName(session.settings.source))").font(.caption).foregroundStyle(
                        .secondary)
                } else {
                    Text("\(languageName(session.settings.source)) → \(languageName(session.settings.target))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let line = session.line {
                    if !line.original.isEmpty {
                        Text(line.original).foregroundStyle(session.settings.captionsOnly ? .primary : .secondary)
                    }
                    if !line.translation.isEmpty { Text(line.translation).font(.title3.weight(.medium)) }
                }
                Label(
                    session.settings.direction == .ahead ? "In Front" : "All Around",
                    systemImage: "mic"
                ).font(.caption).foregroundStyle(.secondary)
                HStack {
                    if session.phase != .waitingForGlasses && session.phase != .unavailable {
                        Button(
                            session.phase == .paused ? "Resume" : "Pause",
                            systemImage: session.phase == .paused ? "play.fill" : "pause.fill"
                        ) {
                            Task {
                                if session.phase == .paused {
                                    await model.runtime.resumeTranslation()
                                } else {
                                    await model.runtime.pauseTranslation()
                                }
                            }
                        }.buttonStyle(.glass)
                    }
                    Button("End", systemImage: "stop.fill", role: .destructive) {
                        Task { await model.runtime.stopTranslation() }
                    }.buttonStyle(.glassProminent).tint(.red)
                }
                .controlSize(.large)
            }.padding(.vertical, 8)
        } footer: {
            if session.settings.captionsOnly != captionsOnly {
                Text(
                    session.settings.captionsOnly
                        ? "End Live Captions to start translation." : "End translation to start Live Captions.")
            } else {
                Text("Language and display changes apply to the next session.")
            }
        }
    }

    private func languageRow(source: Bool) -> some View {
        let name = source ? "From" : "To"
        let selection = source ? options.source : options.target
        let choices = Set(model.state.account.voiceOptions + [options.source, options.target]).sorted {
            languageName($0) < languageName($1)
        }
        return NavigationLink {
            List(choices, id: \.self) { code in
                LanguageChoice(languageName(code), selected: selection == code) {
                    if (source ? options.target : options.source) == code {
                        swap()
                    } else if source {
                        model.speechPreference(\.translation.source).wrappedValue = code
                    } else {
                        model.speechPreference(\.translation.target).wrappedValue = code
                    }
                }
            }
            .navigationTitle(source ? "Translate From" : "Translate To")
        } label: {
            LabeledContent(name, value: languageName(selection))
        }
        .accessibilityValue(languageName(selection))
        .accessibilityIdentifier(source ? "translation-source" : "translation-target")
    }

    private func swap() {
        var settings = options
        settings.target = options.source
        settings.source = options.target
        model.speechPreference(\.translation).wrappedValue = settings
    }
}

struct AssistantView: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        Form {
            if let assistant = model.state.speech.assistant {
                Section {
                    VStack(alignment: .leading, spacing: 14) {
                        Label(assistant.phase.label, systemImage: "sparkles")
                            .font(.headline).foregroundStyle(.purple)
                        if !assistant.question.isEmpty {
                            Text(assistant.question).foregroundStyle(.secondary)
                        }
                        if !assistant.answer.isEmpty {
                            Text(assistant.answer).font(.body)
                        }
                        Button("Close Assistant", systemImage: "xmark", role: .destructive) {
                            Task { await model.runtime.stopAssistant() }
                        }.buttonStyle(.glass)
                    }.padding(.vertical, 8)
                } footer: {
                    if assistant.shared { Text("Closing the assistant keeps the other session running.") }
                }
            }
            SpeechIssue()
            Section {
                Toggle("Allow AI Assistant", isOn: model.speechPreference(\.allowAssistant))
                    .accessibilityIdentifier("allow-assistant")
                    .disabled(!model.state.speech.preferences.allowAssistant && !model.canAllowSpeech)
            } footer: {
                if !model.canAllowSpeech && !model.state.speech.preferences.allowAssistant {
                    Text("Connect your glasses and sign in to RayNeo to allow voice questions.")
                }
                Text(
                    "When you ask a question from your glasses, ReiNeo sends live audio to RayNeo until you finish speaking. Questions and answers are saved in History on this iPhone."
                )
            }
            Section {
                NavigationLink {
                    VoiceLanguageView()
                } label: {
                    LabeledContent(
                        "Voice Language", value: model.state.account.voice.map(languageName) ?? "Account")
                }
                if model.connected {
                    NavigationLink("Crown Shortcuts") { MotionView() }
                }
            } footer: {
                Text(
                    "Use the crown or voice wake on your glasses. During translation the assistant hears only the part after you call it."
                )
            }
            SpeechLinks()
        }
        .navigationTitle("AI Assistant")
        .navigationBarTitleDisplayMode(.inline)
    }
}

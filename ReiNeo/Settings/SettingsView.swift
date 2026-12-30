import ReiNeoKit
import SwiftUI

private enum SettingsGroup: String, CaseIterable {
    case profile
    case speech = "Speech"
    case library = "Library"
    case connections = "Connections"
    case glasses = "Glasses"
    case tools

    var title: String? {
        switch self {
        case .profile, .tools: nil
        default: rawValue
        }
    }

    var items: [Setting] {
        switch self {
        case .profile: [.account]
        case .speech: [.voice, .translation, .captions, .assistant, .answers, .rewind]
        case .library: [.recordings, .lifeLog, .history, .scripts, .walks]
        case .connections: [.connection, .schedule, .muse]
        case .glasses: [.display, .dashboard, .motion, .language, .privacy, .notifications, .focus]
        case .tools: [.mac, .storage, .activity]
        }
    }
}

private enum Setting: String {
    case account = "RayNeo Account"
    case voice = "Voice Language"
    case translation = "Live Translation"
    case captions = "Live Captions"
    case assistant = "AI Assistant"
    case answers = "Conversation Assist"
    case rewind = "Live Rewind"
    case recordings = "Recordings"
    case lifeLog = "Life Log"
    case history = "History"
    case scripts = "Scripts"
    case walks = "Walking Routes"
    case connection = "Connection Details"
    case schedule = "Schedule"
    case muse = "Muse"
    case display = "Display & Brightness"
    case dashboard = "Dashboard"
    case motion = "Crown & Gestures"
    case language = "Glasses Language"
    case privacy = "Microphone & Voice Wake"
    case notifications = "Notifications"
    case focus = "Focus"
    case mac = "Mac Link"
    case storage = "Storage & Logs"
    case activity = "Connection Activity"

    var keywords: String {
        switch self {
        case .account: "sign in out email password login logout"
        case .voice: "recognition assistant account language"
        case .translation: "translate source target language subtitles"
        case .captions: "language subtitles transcript"
        case .assistant: "ask question"
        case .answers: "answers prompts"
        case .rewind: "replay recall"
        case .recordings: "record microphone playback audio files"
        case .lifeLog: "timeline memories"
        case .history: "conversations translations transcript search"
        case .scripts: "teleprompter prompting"
        case .walks: "map directions navigation location GPS GPX"
        case .connection:
            "find nearby glasses pairing bluetooth reconnect MFi BLE accessory setup firmware battery charging case temperature capabilities network hardware resolution system status"
        case .schedule: "calendar events"
        case .muse: "relay messages"
        case .display: "auto brightness position distance height auto lock timeout"
        case .dashboard: "widgets world clock time zone"
        case .motion: "double tap long press scroll head angle raise to wake"
        case .language: "display menu"
        case .privacy: "privacy assistant LED indicator light brightness wake word wakeword"
        case .notifications: "alerts apps sharing ANCS"
        case .focus: "do not disturb automatic schedule quiet hours"
        case .mac: "tailscale logs remote control"
        case .storage: "space files recordings diagnostics logs"
        case .activity: "events bluetooth MFi BLE"
        }
    }
}

struct SettingsView: View {
    @Environment(GlassesModel.self) private var model
    @State private var query = ""

    var body: some View {
        let groups = matches
        Form {
            ForEach(groups, id: \.group) { group, items in
                Section {
                    ForEach(items, id: \.self) { item in
                        row(item)
                    }
                } header: {
                    if let title = group.title { Text(title) }
                } footer: {
                    if group == .glasses && !model.connected {
                        Text("Connect your glasses to change these settings.")
                    }
                }
                .disabled(group == .glasses && !model.connected)
            }
        }
        .overlay {
            if groups.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .navigationTitle("Settings")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Settings")
        .toolbar { if model.connected { RefreshButton() } }
    }

    private var matches: [(group: SettingsGroup, items: [Setting])] {
        let terms = query.split { !$0.isLetter && !$0.isNumber }
        return SettingsGroup.allCases.compactMap { group in
            let items = group.items.filter { item in
                if item == .focus && model.connected && model.info.focus == nil { return false }
                guard !terms.isEmpty else { return true }
                var index = [group.title ?? "", item.rawValue, item.keywords]
                switch item {
                case .voice:
                    index += model.state.account.voiceOptions.map(languageName)
                    if model.connected, model.info.voiceLanguage != nil {
                        index += (model.info.voiceLanguageModes ?? []).map(languageName)
                    }
                case .language: index += model.info.languages.map(languageName)
                case .privacy where model.connected && model.info.wakeWord != nil:
                    index += WakeWord.allCases.map(\.label)
                    index += ["OK RayNeo", "小雷小雷"]
                default: break
                }
                let text = index.joined(separator: " ")
                return terms.allSatisfy { text.localizedStandardContains($0) }
            }
            return items.isEmpty ? nil : (group, items)
        }
    }

    @ViewBuilder
    private func row(_ item: Setting) -> some View {
        switch item {
        case .account:
            NavigationLink {
                AccountView()
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 46))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.blue.gradient)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.rawValue).font(.headline)
                        Text(model.state.account.email ?? "Sign in for voice services")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
            }
            .accessibilityIdentifier("account")
        case .voice:
            link(
                item, "waveform", .purple, "voice-language",
                value: model.state.account.voice.map(languageName) ?? "Account"
            ) { VoiceLanguageView() }
        case .translation:
            link(item, "translate", .blue, "translation") { TranslationView() }
        case .captions:
            link(item, "captions.bubble.fill", .teal, "captions") { TranslationView(captionsOnly: true) }
        case .assistant:
            link(item, "sparkles", .purple, "assistant") { AssistantView() }
        case .answers:
            link(item, "bubble.left.and.bubble.right.fill", .indigo, "conversation-assist") { AnswersView() }
        case .rewind:
            link(item, "gobackward", .teal, "live-rewind") { RewindView() }
        case .recordings:
            link(item, "waveform", .red, "recordings") { RecordingsView() }
        case .lifeLog:
            link(item, "clock.arrow.circlepath", .mint, "life-log") { LifeLogView() }
        case .history:
            link(item, "clock.arrow.circlepath", .indigo, "history") { HistoryView() }
        case .scripts:
            link(item, "text.alignleft", .orange, "scripts") { ScriptsView() }
        case .walks:
            link(item, "figure.walk", .green, "walks") { WalksView() }
        case .connection:
            if model.state.connection == .unpaired {
                Button(action: model.findGlasses) {
                    RowLabel("Find Nearby Glasses", "eyeglasses", .blue)
                }
                .disabled(model.setup.showing || model.state.systemSetup.waitingForPicker)
                .accessibilityIdentifier("connection")
            } else {
                link(item, "antenna.radiowaves.left.and.right", .blue, "connection") { ConnectionView() }
            }
        case .schedule:
            ScheduleLink()
        case .muse:
            link(
                item, "bubble.left.fill", .purple, "muse",
                value: model.state.muse.allowed ? model.state.muse.summary : nil
            ) { MuseView() }
        case .display:
            link(item, "sun.max.fill", .blue, "display") { DisplayView() }
        case .dashboard:
            DashboardLink()
        case .motion:
            link(item, "digitalcrown.horizontal.press.fill", .orange, "motion") { MotionView() }
        case .language:
            link(item, "globe", .teal, "glasses-language", value: model.info.language.map(languageName)) {
                GlassesLanguageView()
            }
        case .privacy:
            link(item, "mic.fill", .red, "privacy") { PrivacyView() }
        case .notifications:
            link(item, "bell.badge.fill", .red, "notifications") { NotificationsView() }
        case .focus:
            link(item, "moon.fill", .indigo, "focus", value: model.info.focus.map { $0 ? "On" : "Off" }) {
                FocusView()
            }
        case .mac:
            link(item, "laptopcomputer", .gray, "mac-link", value: model.state.mac.status.label) { MacLinkView() }
        case .storage:
            link(item, "internaldrive.fill", .indigo, "storage") { StorageView() }
        case .activity:
            link(item, "waveform.path.ecg", .green, "activity") { ActivityView() }
        }
    }

    private func link<Destination: View>(
        _ item: Setting, _ symbol: String, _ color: Color, _ id: String,
        value: String? = nil, @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink(destination: destination()) {
            LabeledContent {
                if let value { Text(value) }
            } label: {
                RowLabel(item.rawValue, symbol, color)
            }
        }
        .accessibilityIdentifier(id)
    }
}

struct VerifiedSettings<Content: View>: View {
    @Environment(GlassesModel.self) private var model
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        Group {
            if !model.connected {
                ContentUnavailableView(
                    "Glasses Disconnected", systemImage: "antenna.radiowaves.left.and.right.slash",
                    description: Text("Settings will be available when your glasses reconnect."))
            } else {
                Form { content }
                    .disabled(!model.canEdit)
                    .refreshable { await model.runtime.refresh() }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.state.pendingChange != nil {
                ProgressView().accessibilityLabel("Checking the new setting")
            } else {
                RefreshButton()
            }
        }
    }
}

struct SettingToggle: View {
    @Environment(GlassesModel.self) private var model
    let title: String
    let value: Bool
    let change: (Bool) -> DeviceChange

    init(_ title: String, value: Bool, change: @escaping (Bool) -> DeviceChange) {
        self.title = title
        self.value = value
        self.change = change
    }

    var body: some View {
        Toggle(title, isOn: Binding(get: { value }, set: { model.apply(change($0)) }))
    }
}

private extension WakeWord {
    var label: String {
        switch self {
        case .xiaoLei: "Xiao Lei Xiao Lei"
        case .rayNeo: "Hey RayNeo"
        }
    }
}

struct PrivacyView: View {
    @Environment(GlassesModel.self) private var model
    var body: some View {
        VerifiedSettings("Microphone & Voice Wake") {
            Section {
                if let value = model.info.microphone {
                    SettingToggle("Glasses Microphone", value: value, change: DeviceChange.microphone)
                } else {
                    LabeledContent("Microphone", value: "Not reported")
                }
                if let value = model.info.microphoneActive {
                    LabeledContent("Microphone Activity", value: value ? "In use" : "Idle")
                }
            } footer: {
                Text("Controls the microphone on your glasses. Voice services also require a RayNeo account.")
            }
            if let auto = model.info.indicatorAutomatic, let level = model.info.indicatorBrightness {
                Section("Indicator Light") {
                    SettingToggle("Automatic Brightness", value: auto) { .indicator(level, automatic: $0) }
                    Stepper(
                        value: Binding(
                            get: { level },
                            set: { model.apply(.indicator($0, automatic: false)) }),
                        in: 1...6
                    ) {
                        LabeledContent("Brightness", value: "\(level) / 6")
                    }
                    .disabled(auto)
                }
            }
            Section {
                if let enabled = model.info.assistantEnabled {
                    SettingToggle("Assistant", value: enabled, change: DeviceChange.assistant)
                }
                if let wake = model.info.voiceWake {
                    SettingToggle("Voice Wake", value: wake, change: DeviceChange.voiceWake)
                } else {
                    LabeledContent("Voice Wake", value: "Not reported")
                }
                if let word = model.info.wakeWord {
                    Picker(
                        "Wake Word",
                        selection: Binding(get: { word }, set: { model.apply(.wakeWord($0)) })
                    ) {
                        ForEach(WakeWord.allCases, id: \.self) { word in
                            Text(word.label).tag(word)
                        }
                    }
                    .pickerStyle(.navigationLink)
                }
                NavigationLink("Voice Language") { VoiceLanguageView() }
            } footer: {
                if model.info.voiceWake == nil {
                    Text("These glasses haven’t reported a voice wake setting.")
                } else if let word = model.info.wakeWord {
                    switch word {
                    case .rayNeo:
                        Text("With Voice Wake on, say “Hey RayNeo” or “OK RayNeo” to start the assistant.")
                    case .xiaoLei:
                        Text("With Voice Wake on, say “Xiao Lei Xiao Lei” (小雷小雷) in Mandarin to start the assistant.")
                    }
                }
            }
        }
    }
}

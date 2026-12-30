import ReiNeoKit
import SwiftUI

private enum SettingsGroup: String, CaseIterable {
    case profile
    case features
    case glasses = "Glasses"
    case tools

    var title: String? {
        switch self {
        case .profile, .features, .tools: nil
        default: rawValue
        }
    }

    var items: [Setting] {
        switch self {
        case .profile: [.account, .voice]
        case .features: [.assistant, .rewind, .history, .schedule]
        case .glasses: [.display, .motion, .language, .privacy, .notifications]
        case .tools: [.mac]
        }
    }
}

private enum Setting: String {
    case account = "RayNeo Account"
    case voice = "Voice Language"
    case assistant = "AI Assistant"
    case rewind = "Live Rewind"
    case history = "History"
    case schedule = "Schedule"
    case display = "Display & Brightness"
    case motion = "Crown & Gestures"
    case language = "Glasses Language"
    case privacy = "Microphone & Voice Wake"
    case notifications = "Notifications"
    case mac = "Mac Link"

    var keywords: String {
        switch self {
        case .account: "sign in out email password login logout"
        case .voice: "speech recognition assistant account language"
        case .assistant: "ask question"
        case .rewind: "replay recall"
        case .history: "conversations translations transcript search"
        case .schedule: "calendar events"
        case .display: "auto brightness position distance height auto lock timeout"
        case .motion: "double tap long press scroll head angle raise to wake"
        case .language: "display menu"
        case .privacy: "privacy assistant LED indicator light brightness wake word wakeword"
        case .notifications: "alerts apps sharing ANCS"
        case .mac: "tailscale logs remote control"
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
        case .assistant:
            link(item, "sparkles", .purple, "assistant", value: model.state.speech.assistant?.phase.label) {
                AssistantView()
            }
        case .rewind:
            let phase = model.state.rewind.phase
            link(item, "gobackward", .teal, "live-rewind", value: phase == .idle ? nil : phase.title) {
                RewindView()
            }
        case .history:
            link(item, "clock.arrow.circlepath", .indigo, "history") { HistoryView() }
        case .schedule:
            link(item, "calendar", .red, "schedule") { ScheduleView() }
        case .display:
            let brightness = model.info.brightness.map { model.info.automatic == true ? "Auto · \($0)" : "\($0)" }
            link(item, "sun.max.fill", .blue, "display", value: brightness) { DisplayView() }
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
        case .mac:
            link(item, "laptopcomputer", .gray, "mac-link", value: model.state.mac.status.label) { MacLinkView() }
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

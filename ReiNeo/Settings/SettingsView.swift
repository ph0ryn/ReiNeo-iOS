import ReiNeoKit
import SwiftUI

struct SettingsView: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        Form {
            Section {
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
                            Text("RayNeo Account").font(.headline)
                            Text(model.state.account.email ?? "Sign in for voice services")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .accessibilityIdentifier("account")
            }
            Section("Speech") {
                NavigationLink {
                    VoiceLanguageView()
                } label: {
                    LabeledContent {
                        if let code = model.state.account.voice {
                            Text(languageName(code))
                        } else {
                            Text("Account")
                        }
                    } label: {
                        RowLabel("Voice Language", "waveform", .purple)
                    }
                }
                .accessibilityIdentifier("voice-language")
                NavigationLink {
                    TranslationView()
                } label: {
                    RowLabel("Live Translation", "translate", .blue)
                }
                .accessibilityIdentifier("translation")
                NavigationLink {
                    TranslationView(captionsOnly: true)
                } label: {
                    RowLabel("Live Captions", "captions.bubble.fill", .teal)
                }
                .accessibilityIdentifier("captions")
                NavigationLink {
                    AssistantView()
                } label: {
                    RowLabel("AI Assistant", "sparkles", .purple)
                }
                .accessibilityIdentifier("assistant")
                NavigationLink {
                    AnswersView()
                } label: {
                    RowLabel("Conversation Assist", "bubble.left.and.bubble.right.fill", .indigo)
                }
                .accessibilityIdentifier("conversation-assist")
                NavigationLink {
                    RewindView()
                } label: {
                    RowLabel("Live Rewind", "gobackward", .teal)
                }
                .accessibilityIdentifier("live-rewind")
            }
            Section("Library") {
                NavigationLink {
                    RecordingsView()
                } label: {
                    RowLabel("Recordings", "waveform", .red)
                }
                .accessibilityIdentifier("recordings")
                NavigationLink {
                    LifeLogView()
                } label: {
                    RowLabel("Life Log", "clock.arrow.circlepath", .mint)
                }
                .accessibilityIdentifier("life-log")
                NavigationLink {
                    HistoryView()
                } label: {
                    RowLabel("History", "clock.arrow.circlepath", .indigo)
                }
                .accessibilityIdentifier("history")
                NavigationLink {
                    ScriptsView()
                } label: {
                    RowLabel("Scripts", "text.alignleft", .orange)
                }
                .accessibilityIdentifier("scripts")
                NavigationLink {
                    WalksView()
                } label: {
                    RowLabel("Walking Routes", "figure.walk", .green)
                }
                .accessibilityIdentifier("walks")
            }
            Section("Connections") {
                ScheduleLink()
                NavigationLink {
                    MuseView()
                } label: {
                    LabeledContent {
                        if model.state.muse.allowed { Text(model.state.muse.summary) }
                    } label: {
                        RowLabel("Muse", "bubble.left.fill", .purple)
                    }
                }
                .accessibilityIdentifier("muse")
            }
            Section {
                NavigationLink {
                    DisplayView()
                } label: {
                    RowLabel("Display & Brightness", "sun.max.fill", .blue)
                }
                DashboardLink()
                NavigationLink {
                    MotionView()
                } label: {
                    RowLabel("Crown & Gestures", "digitalcrown.horizontal.press.fill", .orange)
                }
                NavigationLink {
                    GlassesLanguageView()
                } label: {
                    RowLabel("Glasses Language", "globe", .teal)
                }
                NavigationLink {
                    PrivacyView()
                } label: {
                    RowLabel("Microphone & Voice Wake", "mic.fill", .red)
                }
                NavigationLink {
                    NotificationsView()
                } label: {
                    RowLabel("Notifications", "bell.badge.fill", .red)
                }
                FocusControl()
            } header: {
                Text("Glasses")
            } footer: {
                if !model.connected { Text("Connect your glasses to change these settings.") }
            }
            .disabled(!model.connected)
            Section {
                NavigationLink {
                    MacLinkView()
                } label: {
                    LabeledContent {
                        Text(model.state.mac.status.label)
                    } label: {
                        RowLabel("Mac Link", "laptopcomputer", .gray)
                    }
                }
                .accessibilityIdentifier("mac-link")
                NavigationLink {
                    StorageView()
                } label: {
                    RowLabel("Storage & Logs", "internaldrive.fill", .indigo)
                }
                .accessibilityIdentifier("storage")
                NavigationLink {
                    ActivityView()
                } label: {
                    RowLabel("Connection Activity", "waveform.path.ecg", .green)
                }
            }
        }
        .navigationTitle("Settings")
        .toolbar { if model.connected { RefreshButton() } }
    }
}

struct FocusControl: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        if let enabled = model.info.focus {
            Toggle(isOn: Binding(get: { enabled }, set: { model.apply(.focus($0)) })) {
                RowLabel("Focus", "moon.fill", .indigo)
            }
            .disabled(!model.canEdit)
        }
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
                NavigationLink("Voice Language") { VoiceLanguageView() }
            } footer: {
                if model.info.voiceWake == nil {
                    Text("These glasses haven’t reported a voice wake setting.")
                }
            }
        }
    }
}

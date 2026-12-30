import ReiNeoKit
import SwiftUI

private extension GlassesApp {
    func issue(in state: GlassesState) -> String? {
        switch key {
        case "recorder": state.recording.issue
        case "conversationAssist": state.answers.issue
        case "prompter": state.prompt.issue
        case "calendar": state.schedule.issue
        case "musechat": state.muse.voiceIssue ?? state.muse.issue
        default: nil
        }
    }
}

private struct LauncherIcon: View {
    let app: GlassesApp

    var body: some View {
        Image(systemName: app.icon)
            .font(.title3.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(app.color.gradient, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct RunningAppCard: View {
    @Environment(GlassesModel.self) private var model
    let app: GlassesApp

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            NavigationLink(value: app.id) {
                HStack(spacing: 12) {
                    LauncherIcon(app: app)
                    Text(app.name).font(.headline)
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("launcher-open-\(app.key)")
            Divider()
            switch app.key {
            case "translation", "aiSubtitle":
                if let session = model.state.speech.translation {
                    LiveTranslationPanel(session: session, compact: true)
                }
            case "conversationAssist": ConversationPanel(compact: true)
            case "recorder":
                RecorderControls()
                if model.state.mac.logs {
                    Text("Mac Link is also forwarding audio to your Mac.").font(.footnote).foregroundStyle(.orange)
                }
            case "prompter":
                if let script = model.state.prompt.script {
                    Text(script.title).font(.headline).lineLimit(2)
                    ScriptControls(script: script)
                }
            default: EmptyView()
            }
            if let issue = app.issue(in: model.state) {
                Label(issue, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
    }
}

struct LauncherCard: View {
    @Environment(GlassesModel.self) private var model
    let app: GlassesApp
    let present: (LauncherSheet) -> Void

    private var state: GlassesState { model.state }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            NavigationLink(value: app.id) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        LauncherIcon(app: app)
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.name).font(.headline)
                        if let issue = app.issue(in: state) {
                            Text(issue).font(.footnote).foregroundStyle(.orange)
                        } else if let subtitle {
                            Text(subtitle).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("launcher-open-\(app.key)")
            actions
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
    }

    private var subtitle: String? {
        func language(_ code: String) -> String {
            languageName(String(code.prefix { $0 != "-" }))
        }
        switch app.key {
        case "translation":
            let pair = state.speech.preferences.translation
            return "\(language(pair.source)) → \(language(pair.target))"
        case "aiSubtitle": return state.account.voice.map(language) ?? "Voice Language"
        case "conversationAssist": return language(state.answers.settings.language)
        case "recorder": return state.mac.logs ? "iPhone & Mac Link" : "Saved on iPhone"
        case "prompter": return "From your scripts"
        case "todo":
            if state.toDos.busy { return "Checking…" }
            guard state.toDos.loaded else { return "On your glasses" }
            return "\(state.toDos.items.count { !$0.completed }) open"
        case "calendar":
            if state.schedule.busy { return "Checking…" }
            guard state.schedule.loaded else { return "On your glasses" }
            let count = state.schedule.items.count
            return count == 1 ? "1 event" : "\(count) events"
        case "focusmode": return "On your glasses"
        case "musechat": return state.muse.summary
        default: return nil
        }
    }

    @ViewBuilder private var actions: some View {
        switch app.controls(in: state) {
        case .busy(let reason):
            Text(reason).font(.footnote).foregroundStyle(.secondary)
        case .blocked(let reason):
            NavigationLink(value: app.id) {
                Label("Set Up", systemImage: "gearshape").frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Set Up \(app.name)")
            .accessibilityHint(reason)
        default:
            switch app.key {
            case "translation", "aiSubtitle":
                action("Start", "play.fill") {
                    Task { await model.runtime.startTranslation(captionsOnly: app.key == "aiSubtitle") }
                }
            case "conversationAssist":
                action("Start", "play.fill") { Task { await model.runtime.startAnswers() } }
            case "recorder":
                action("Record", "record.circle", label: "Start Recording") {
                    Task { await model.runtime.startRecording() }
                }
            case "prompter":
                action("Choose", "doc.text", label: "Choose Script") { present(.script) }
            case "todo":
                action("Add", "plus", label: "Add To-Do") { present(.toDo) }
                    .disabled(state.toDos.busy || state.schedule.busy)
            case "calendar":
                if state.schedule.loaded {
                    action("Choose", "calendar.badge.plus", label: "Choose Events") { present(.events) }
                        .disabled(!model.canChooseEvents)
                } else {
                    action("Check", "arrow.clockwise") { Task { await model.runtime.loadSchedule() } }
                        .disabled(state.schedule.busy)
                }
            case "focusmode":
                if model.info.canSetFocus {
                    FocusControl(compact: true)
                } else {
                    action("Refresh", "arrow.clockwise") { Task { await model.runtime.refresh() } }
                        .disabled(!model.canEdit)
                }
            case "musechat":
                if state.muse.voice != .idle {
                    action("Cancel", "mic.slash", label: "Cancel Muse Voice Input") {
                        Task { await model.runtime.stopMuseVoice() }
                    }
                } else {
                    action("Refresh", "arrow.clockwise") {
                        Task { await model.runtime.refreshMuse() }
                    }
                    .disabled(!model.info.supportsMuse || state.muse.pending != nil)
                }
            default: EmptyView()
            }
        }
    }

    private func action(
        _ title: String, _ icon: String, label: String? = nil, perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity, minHeight: 28)
        }
        .buttonStyle(.glass)
        .foregroundStyle(app.color)
        .accessibilityLabel(label ?? "\(title) \(app.name)")
        .accessibilityIdentifier("launcher-start-\(app.key)")
    }
}

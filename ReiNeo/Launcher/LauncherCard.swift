import ReiNeoKit
import SwiftUI

private extension AppItem {
    func issue(in state: GlassesState) -> String? {
        switch id {
        case .recordings: state.recording.issue
        case .answers: state.answers.issue
        case .teleprompter: state.prompt.issue
        case .schedule: state.schedule.issue
        case .muse: state.muse.voiceIssue ?? state.muse.issue
        default: nil
        }
    }
}

private struct LauncherIcon: View {
    let app: AppItem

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
    let app: AppItem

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
            .accessibilityIdentifier("app-open-\(app.name)")
            Divider()
            switch app.id {
            case .translation, .captions:
                if let session = model.state.speech.translation {
                    LiveTranslationPanel(session: session, compact: true)
                }
            case .answers: ConversationPanel(compact: true)
            case .recordings:
                RecorderControls()
                if model.state.mac.logs {
                    Text("Mac Link is also forwarding audio to your Mac.").font(.footnote).foregroundStyle(.orange)
                }
            case .teleprompter:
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
    let app: AppItem
    let present: (LauncherSheet) -> Void

    private var state: GlassesState { model.state }
    private var isTranslating: Bool { state.speech.translation?.settings.captionsOnly == false }
    private var controls: SessionControls? { app.id.controls(in: state) }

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
            .accessibilityIdentifier("app-open-\(app.name)")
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
        if let activity = app.activity(in: state) { return activity }
        switch app.id {
        case .translation:
            let pair = state.speech.preferences.translation
            return "\(language(pair.source)) → \(language(pair.target))"
        case .captions: return state.account.voice.map(language) ?? "Voice Language"
        case .answers: return language(state.answers.settings.language)
        case .recordings: return state.mac.logs ? "iPhone & Mac Link" : "Saved on iPhone"
        case .teleprompter: return "Scripts"
        case .navigation: return "Walking Routes"
        case .toDos:
            if state.toDos.busy { return "Checking…" }
            guard state.toDos.loaded else { return "On your glasses" }
            return "\(state.toDos.items.count { !$0.completed }) open"
        case .schedule:
            if state.schedule.busy { return "Checking…" }
            guard state.schedule.loaded else { return "On your glasses" }
            let count = state.schedule.items.count
            return count == 1 ? "1 event" : "\(count) events"
        case .focus: return "On your glasses"
        case .muse: return state.muse.summary
        default: return nil
        }
    }

    @ViewBuilder private var actions: some View {
        switch controls {
        case .busy(let reason) where !isTranslating:
            Text(reason).font(.footnote).foregroundStyle(.secondary)
        case .blocked(let reason) where model.connected:
            NavigationLink(value: app.id) {
                Label("Set Up", systemImage: "gearshape").frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Set Up \(app.name)")
            .accessibilityHint(reason)
        default:
            switch app.id {
            case .translation, .captions:
                action("Start", "play.fill") {
                    Task { await model.runtime.startTranslation(captionsOnly: app.id == .captions) }
                }
            case .answers:
                action("Start", "play.fill") { Task { await model.runtime.startAnswers() } }
            case .recordings:
                action("Record", "record.circle", label: "Start Recording") {
                    Task { await model.runtime.startRecording() }
                }
            case .teleprompter:
                action("Choose", "doc.text", label: "Choose Script") { present(.script) }
            case .toDos:
                action("Add", "plus", label: "Add To-Do") { present(.toDo) }
                    .disabled(state.toDos.busy || state.schedule.busy)
            case .schedule:
                if state.schedule.loaded {
                    action("Choose", "calendar.badge.plus", label: "Choose Events") { present(.events) }
                        .disabled(!model.canChooseEvents)
                } else {
                    action("Check", "arrow.clockwise") { Task { await model.runtime.loadSchedule() } }
                        .disabled(state.schedule.busy)
                }
            case .focus:
                if model.info.canSetFocus {
                    FocusControl(compact: true)
                } else {
                    action("Refresh", "arrow.clockwise") { Task { await model.runtime.refresh() } }
                        .disabled(!model.canEdit)
                }
            case .muse:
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
        let enabled = model.connected && controls?.blocker == nil
        return Button(action: perform) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity, minHeight: 28)
        }
        .buttonStyle(.glass)
        .disabled(!enabled)
        .foregroundStyle(enabled ? app.color : .secondary)
        .accessibilityLabel(label ?? "\(title) \(app.name)")
        .accessibilityIdentifier("app-action-\(app.name)")
    }
}

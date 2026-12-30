/// A feature on iPhone can be available without a corresponding package on the glasses.
public enum CompanionApp: Hashable, Sendable {
    case translation, captions, answers, recordings, assistant, rewind, lifeLog, history
    case teleprompter, navigation, toDos, schedule, focus, muse
    case other(String)

    public init(package: String) {
        switch package.split(separator: ".").last {
        case "translation": self = .translation
        case "aiSubtitle": self = .captions
        case "conversationAssist": self = .answers
        case "recorder": self = .recordings
        case "ai_memory": self = .lifeLog
        case "prompter": self = .teleprompter
        case "navigation": self = .navigation
        case "todo": self = .toDos
        case "calendar": self = .schedule
        case "focusmode": self = .focus
        case "musechat": self = .muse
        default: self = .other(package)
        }
    }

    public func controls(in state: GlassesState) -> SessionControls? {
        switch self {
        case .recordings: state.recordingControls
        case .translation, .captions: state.translationControls(captionsOnly: self == .captions)
        case .answers: state.answerControls
        case .teleprompter: state.scriptControls()
        default: nil
        }
    }

    static func catalog(including packages: [String]) -> [CompanionApp] {
        let standard: [CompanionApp] = [
            .translation, .captions, .answers, .recordings, .assistant, .rewind, .lifeLog, .history,
            .teleprompter, .navigation, .toDos, .schedule, .focus, .muse,
        ]
        return standard + packages.compactMap { package in
            let app = CompanionApp(package: package)
            if case .other = app { return app }
            return nil
        }
    }
}

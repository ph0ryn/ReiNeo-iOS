/// An app on the glasses, identified by its package name.
public enum CompanionApp: Hashable, Sendable {
    case translation, captions, answers, recordings, lifeLog
    case teleprompter, navigation, toDos, focus, muse
    case other(String)

    private static let standard: [(key: String, app: CompanionApp)] = [
        ("translation", .translation), ("aiSubtitle", .captions),
        ("conversationAssist", .answers), ("recorder", .recordings),
        ("ai_memory", .lifeLog), ("prompter", .teleprompter),
        ("navigation", .navigation), ("todo", .toDos),
        ("focusmode", .focus), ("musechat", .muse),
    ]

    public init(package: String) {
        let key = package.split(separator: ".").last.map(String.init)
        self = Self.standard.first { $0.key == key }?.app ?? .other(package)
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
        standard.map(\.app) + packages.compactMap { package in
            // Calendar sync belongs to Settings even when the inventory includes it.
            guard package.split(separator: ".").last != "calendar" else { return nil }
            let app = CompanionApp(package: package)
            if case .other = app { return app }
            return nil
        }
    }
}

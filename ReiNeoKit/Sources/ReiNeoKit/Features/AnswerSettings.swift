import Foundation

public struct AnswerConfirmation: Equatable, Sendable {
    public let id = UUID()
    public let replacesTranslation: Bool
}

public struct AnswersState: Equatable, Sendable {
    public enum Phase: Sendable, Equatable {
        case idle, confirming, waitingForGlasses, connecting, listening, paused, reconnecting, checkingSession
    }
    public internal(set) var phase: Phase = .idle
    public internal(set) var settings = AnswerSettings(language: "ja-JP")
    public internal(set) var confirmation: AnswerConfirmation?
    public internal(set) var issue: String?
    public internal(set) var question = ""
    public internal(set) var answer = ""
}

extension GlassesInfo {
    public var supportsAnswers: Bool {
        supports("small.conversationassist.main", minimum: [1, 0, 0, 0])
    }

    var streamsAnswers: Bool { supports("small.conversationassist.main", minimum: [1, 0, 0, 1]) }
}

extension GlassesRuntime {
    private static let answerSettingsKey = "answers.settings"

    func restoreAnswerSettings() {
        guard let bytes = defaults.data(forKey: Self.answerSettingsKey) else { return }
        do {
            let settings = try JSONDecoder().decode(AnswerSettings.self, from: bytes)
            guard settings.valid else { throw WireError.malformed }
            state.answers.settings = settings
        } catch {
            answerIssue("Couldn’t load Conversation Assist settings. Review your language and display options.")
        }
    }

    public func updateAnswers<T: Sendable>(_ key: WritableKeyPath<AnswerSettings, T> & Sendable, to value: T) {
        var settings = state.answers.settings
        settings[keyPath: key] = value
        guard settings.valid else {
            answerIssue("Choose a supported language and display duration.")
            return
        }
        guard answers == nil || state.answers.phase == .listening || state.answers.phase == .paused else {
            answerIssue("Wait for Conversation Assist to finish connecting.")
            return
        }
        let previous = state.answers.settings
        do {
            defaults.set(try JSONEncoder().encode(settings), forKey: Self.answerSettingsKey)
        } catch {
            answerIssue("Couldn’t save Conversation Assist settings.")
            return
        }
        state.answers.settings = settings
        state.answers.issue = nil
        if let session = answers, let key = session.audio {
            if settings.language != previous.language, state.answers.phase == .listening {
                audio?.stopListening(key)
                audio?.listen(key)
                connectAnswers(session, key)
            } else if settings.language != previous.language || settings.direction != previous.direction {
                sendSpeech(23, on: session.link, try AnswerWire.result(session.id, code: 1, settings: settings))
            }
        }
        if settings.timeout != previous.timeout, state.info.supportsAnswers, state.connection.ready {
            sendSpeech(
                23, on: answers?.link ?? .ble, try AnswerWire.display(answers?.id, seconds: settings.timeout))
        }
        publish()
    }

    var answerPlan: VoicePlan {
        .answers(language: state.answers.settings.language, streaming: state.info.streamsAnswers)
    }

    func answerIssue(_ text: String) {
        log(text)
        state.answers.issue = text
        publish()
    }

    var answersBlocker: (code: Int, message: String)? {
        guard state.connection.ready else { return (2, "Connect your glasses first.") }
        guard state.account.email != nil else {
            return (8, "Sign in to RayNeo to use Conversation Assist.")
        }
        guard state.info.microphone == true else { return (8, "Allow microphone access on your glasses first.") }
        guard state.info.model != nil, state.info.supportsAnswers else {
            return (4, "Wait for your glasses to confirm Conversation Assist support.")
        }
        guard audio?.interrupted == false else {
            return (4, "Finish the call before starting Conversation Assist.")
        }
        if let owner = audio?.owner, owner.feature != .captions && owner.feature != .answers {
            return (4, "Another feature is using the glasses microphone.")
        }
        return nil
    }
}

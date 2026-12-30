import Foundation

final class AssistantSession {
    enum PendingAnswer {
        case cloud
        case delivery(UInt16)
    }

    let link: Link
    let audio: AudioSession
    let shared: Bool
    let language: String
    var round = UUID().compact
    var recording = false
    var heardSpeech = false
    var listening = true
    var pendingAnswer: PendingAnswer?
    var timer: Task<Void, Never>?

    init(link: Link, audio: AudioSession, shared: Bool, language: String) {
        self.link = link
        self.audio = audio
        self.shared = shared
        self.language = language
    }
}

extension GlassesRuntime {
    private var assistantBlocker: String? {
        guard state.speech.preferences.allowAssistant else { return "Allow AI Assistant in Speech settings." }
        guard state.account.email != nil else { return "Sign in to RayNeo to use the assistant." }
        guard state.account.voice != nil else { return "Choose a voice language in Settings." }
        guard state.info.microphone == true else { return "Allow microphone access on your glasses." }
        guard state.info.assistantEnabled != false else { return "Turn on the assistant on your glasses." }
        guard state.info.model != nil else { return "Wait for glasses settings to load." }
        return nil
    }

    func receiveAssistant(_ message: Message, on link: Link) throws {
        switch try AssistantEvent(message) {
        case .prepare, .ignored: return
        case .wake(let source):
            guard let audio, assistant == nil else { return }
            if let reason = assistantBlocker {
                declineAssistant(reason, on: link)
                return
            }
            guard let language = state.account.voice else { return }
            do {
                let start = try audio.start(.assistant, sharing: source)
                guard !start.duplicate else { return }
                replacedAudio(start.ended)
                let session = AssistantSession(
                    link: link, audio: start.session, shared: source != nil, language: language)
                assistant = session
                startQuestion(session)
            } catch {
                declineAssistant(
                    source == nil
                        ? "Another feature is using the microphone."
                        : "That microphone input is no longer available.", on: link)
            }
        case .audio(let bytes):
            guard let assistant, assistant.recording, !assistant.shared else { return }
            forwardAudio(bytes, from: assistant.audio)
        case .exit: endAssistant(reason: nil)
        case .next:
            guard let assistant, state.speech.assistant?.phase == .complete else { return }
            releaseAnswerTime(assistant)
            assistant.round = UUID().compact
            assistant.listening = true
            assistant.heardSpeech = false
            audio?.listen(assistant.audio)
            startQuestion(assistant)
        }
    }

    private func declineAssistant(_ reason: String, on link: Link) {
        sendSpeech(13, on: link, try AssistantWire.exit(3, error: reason))
        speechIssue(reason)
    }

    private func startQuestion(_ session: AssistantSession) {
        state.speech.issue = nil
        state.speech.assistant = LiveAssistant(shared: session.shared, language: session.language)
        sendSpeech(13, on: session.link, try AssistantWire.control(53, 1))
        startVoice(.assistant(session.language), for: session.audio)
        assistantTimeout(session, after: .seconds(30))
    }

    private func assistantTimeout(_ session: AssistantSession, after duration: Duration) {
        session.timer?.cancel()
        let round = session.round
        session.timer = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            await self?.expireAssistant(round)
        }
    }

    private func expireAssistant(_ round: String) {
        guard !Task.isCancelled, let assistant, assistant.round == round else { return }
        if state.speech.assistant?.phase == .complete {
            endAssistant(reason: 1)
        } else if assistant.listening && !assistant.heardSpeech && state.speech.assistant?.phase == .listening {
            endAssistant(reason: 12)
            speechIssue("The assistant didn’t hear a question.")
        } else {
            endAssistant(reason: 3, error: VoiceFailure.timedOut.localizedDescription)
            speechIssue(VoiceFailure.timedOut.localizedDescription)
        }
    }

    private func heardSpeech(_ session: AssistantSession) {
        guard !session.heardSpeech, session.listening else { return }
        session.heardSpeech = true
        sendSpeech(13, on: session.link, try AssistantWire.control(4, 1))
        assistantTimeout(session, after: .seconds(90))
    }

    private func finishQuestion(_ session: AssistantSession) {
        guard session.listening else { return }
        // Stopping the microphone can also stop the Bluetooth events keeping iOS awake.
        session.pendingAnswer = .cloud
        request(.beginAnswerTime(session.round))
        session.listening = false
        audio?.stopListening(session.audio)
        if session.recording {
            sendSpeech(13, on: session.link, try AssistantWire.control(2, 2))
            session.recording = false
        }
        sendSpeech(13, on: session.link, try AssistantWire.control(4, 2))
        sendSpeech(13, on: session.link, try AssistantWire.control(9, 3))
        state.speech.assistant?.phase = .thinking
        assistantTimeout(session, after: .seconds(45))
    }

    private func releaseAnswerTime(_ session: AssistantSession) {
        guard session.pendingAnswer != nil else { return }
        session.pendingAnswer = nil
        request(.endAnswerTime(session.round))
    }

    func checkAnswerDelivery(_ device: DeviceSession) {
        guard let assistant, case .delivery(let number) = assistant.pendingAnswer,
            !device.awaitsAcknowledgment(number)
        else { return }
        releaseAnswerTime(assistant)
    }

    func answerTimeExpired(_ round: String) {
        guard let assistant, assistant.round == round, let pending = assistant.pendingAnswer else { return }
        // UIKit has already ended the task. A completed answer may still get its transport ACK.
        assistant.pendingAnswer = nil
        guard !active, case .cloud = pending else { return }
        failVoice(assistant.audio, "Background time ran out before the assistant could finish. Ask again.")
    }

    func assistantEvent(_ event: VoiceEvent, _ key: AudioSession) {
        guard let session = assistant, key == session.audio else { return }
        let link = session.link
        switch event {
        case .ready:
            if !session.shared {
                session.recording = true
                sendSpeech(13, on: link, try AssistantWire.control(2, 1))
            }
            sendSpeech(13, on: link, try AssistantWire.control(9, 4))
            state.speech.assistant?.phase = .listening
            assistantTimeout(session, after: .seconds(10))
        case .speechBegan: heardSpeech(session)
        case .speechEnded, .thinking: finishQuestion(session)
        case .transcript(let text, let final):
            guard !text.isEmpty else { return }
            guard text.utf8.count <= 8192 else {
                failVoice(key, "The question was too long.")
                return
            }
            heardSpeech(session)
            state.speech.assistant?.question = text
            sendSpeech(13, on: link, try AssistantWire.asr(text, final: final))
            if final { finishQuestion(session) }
        case .responding:
            finishQuestion(session)
            state.speech.assistant?.phase = .responding
            sendSpeech(13, on: link, try AssistantWire.control(9, 2))
        case .answer(let text, let final):
            finishQuestion(session)
            if state.speech.assistant?.phase != .responding {
                sendSpeech(13, on: link, try AssistantWire.control(9, 2))
            }
            let question = state.speech.assistant?.question ?? ""
            let answer = (state.speech.assistant?.answer ?? "") + text
            guard answer.utf8.count <= 32768 else {
                failVoice(key, "The answer was too long.")
                return
            }
            state.speech.assistant?.answer = answer
            state.speech.assistant?.phase = .responding
            let round = session.round
            sendSpeech(
                13, on: link,
                try AssistantWire.answer(
                    sid: key.id.compact, round: round, question: question, text: text, final: final))
            if final {
                let end = sendSpeech(13, on: link, try Message(type: 12, object: [:]))
                if let number = end, session.pendingAnswer != nil {
                    session.pendingAnswer = .delivery(number)
                } else {
                    releaseAnswerTime(session)
                }
                let now = Date()
                archive {
                    try await $0.saveAnswer(
                        question: question, answer: answer, session: key.id, round: round, at: now)
                }
                state.speech.assistant?.phase = .complete
                cancelVoice(.assistant)
                assistantTimeout(session, after: .seconds(60))
            }
        case .finished: endAssistant(reason: 1)
        case .caption, .dictation, .hint: break
        }
    }

    public func stopAssistant() { endAssistant(reason: 1) }

    func endAssistant(reason: Int?, error: String? = nil) {
        guard let session = assistant else { return }
        releaseAnswerTime(session)
        self.assistant = nil
        cancelVoice(.assistant)
        session.timer?.cancel()
        audio?.end(session.audio)
        if let reason {
            if session.recording { sendSpeech(13, on: session.link, try AssistantWire.control(2, 2)) }
            sendSpeech(13, on: session.link, try AssistantWire.exit(reason, error: error))
        }
        state.speech.assistant = nil
        if captions?.endAfterAssistant == true { endTranslation(reason: 7) }
        publish()
    }
}

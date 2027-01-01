import Foundation

final class AssistantSession {
    let link: Link
    let audio: AudioSession
    private(set) var live: LiveAssistant
    private(set) var round = UUID().compact
    private var heardSpeech = false
    private let timeout = SessionDeadline()
    private let expire: @Sendable (String) async -> Void

    var recording: Bool { !live.shared && live.phase == .listening }
    var silent: Bool { live.phase == .listening && !heardSpeech }

    init(
        link: Link, audio: AudioSession, shared: Bool, language: String,
        expire: @escaping @Sendable (String) async -> Void
    ) {
        self.link = link
        self.audio = audio
        self.expire = expire
        live = LiveAssistant(shared: shared, language: language)
        watch(for: .seconds(30))
    }

    private func watch(for delay: Duration) {
        timeout.arm(after: delay) { [expire, round] in await expire(round) }
    }

    func nextQuestion() -> String? {
        guard live.phase == .complete else { return nil }
        let previous = round
        round = UUID().compact
        heardSpeech = false
        live = LiveAssistant(shared: live.shared, language: live.language)
        watch(for: .seconds(30))
        return previous
    }

    func reconnect() { live.phase = .reconnecting }

    func listen() {
        live.phase = .listening
        watch(for: .seconds(10))
    }

    func beginSpeech() -> Bool {
        guard silent else { return false }
        heardSpeech = true
        watch(for: .seconds(90))
        return true
    }

    func updateQuestion(_ text: String) -> Bool {
        guard text.utf8.count <= 8192 else { return false }
        live.question = text
        return true
    }

    func finishQuestion() -> Bool {
        guard live.phase == .listening else { return false }
        live.phase = .thinking
        watch(for: .seconds(45))
        return true
    }

    func beginAnswer() -> Bool {
        guard live.phase == .thinking else { return false }
        live.phase = .responding
        return true
    }

    func appendAnswer(_ text: String) -> Bool {
        guard live.answer.utf8.count + text.utf8.count <= 32768 else { return false }
        live.answer += text
        return true
    }

    func complete() {
        live.phase = .complete
        watch(for: .seconds(60))
    }

    func close() { timeout.cancel() }
}

extension GlassesRuntime {
    private var assistantBlocker: String? {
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
                    link: link, audio: start.session, shared: source != nil, language: language
                ) { [weak self] round in await self?.expireAssistant(round) }
                assistant = session
                startQuestion(session)
            } catch {
                declineAssistant(
                    source == nil
                        ? "Another feature is using the microphone."
                        : "That microphone input is no longer available.", on: link)
            }
        case .audio(let bytes):
            guard let assistant, assistant.recording else { return }
            forwardAudio(bytes, from: assistant.audio)
        case .exit: endAssistant(reason: nil)
        case .next:
            guard let assistant, let previous = assistant.nextQuestion() else { return }
            endCompletion(.assistant(previous))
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
        state.speech.assistant = session.live
        guard sendSpeech(13, on: session.link, try AssistantWire.control(53, 1)) != nil else {
            return assistantStartFailed()
        }
        startVoice(.assistant(session.live.language), for: session.audio)
    }

    private func assistantStartFailed() {
        endAssistant(reason: nil)
        speechIssue("Couldn’t start the assistant on your glasses.")
    }

    private func expireAssistant(_ round: String) {
        guard !Task.isCancelled, let assistant, assistant.round == round else { return }
        if assistant.live.phase == .complete {
            endAssistant(reason: 1)
        } else if assistant.silent {
            endAssistant(reason: 12)
            speechIssue("The assistant didn’t hear a question.")
        } else {
            endAssistant(reason: 3, error: VoiceFailure.timedOut.localizedDescription)
            speechIssue(VoiceFailure.timedOut.localizedDescription)
        }
    }

    private func heardSpeech(_ session: AssistantSession) {
        guard session.beginSpeech() else { return }
        sendSpeech(13, on: session.link, try AssistantWire.control(4, 1))
    }

    private func finishQuestion(_ session: AssistantSession) {
        guard session.finishQuestion() else { return }
        // Stopping the microphone can also stop the Bluetooth events keeping iOS awake.
        beginCompletion(.assistant(session.round))
        audio?.stopListening(session.audio)
        if !session.live.shared {
            sendSpeech(13, on: session.link, try AssistantWire.control(2, 2))
        }
        sendSpeech(13, on: session.link, try AssistantWire.control(4, 2))
        sendSpeech(13, on: session.link, try AssistantWire.control(9, 3))
    }

    private func beginAnswer(_ session: AssistantSession) {
        finishQuestion(session)
        if session.beginAnswer() { sendSpeech(13, on: session.link, try AssistantWire.control(9, 2)) }
    }

    func assistantEvent(_ event: VoiceEvent, _ key: AudioSession) {
        guard let session = assistant, key == session.audio else { return }
        let delivery = state.delivery
        defer {
            if state.speech.assistant != assistant?.live || state.delivery != delivery {
                state.speech.assistant = assistant?.live
                publish()
            }
        }
        let link = session.link
        switch event {
        case .ready:
            guard session.live.shared || sendSpeech(13, on: link, try AssistantWire.control(2, 1)) != nil,
                sendSpeech(13, on: link, try AssistantWire.control(9, 4)) != nil
            else { return assistantStartFailed() }
            session.listen()
        case .speechBegan: heardSpeech(session)
        case .speechEnded, .thinking: finishQuestion(session)
        case .transcript(let text, let final):
            guard !text.isEmpty else { return }
            guard session.updateQuestion(text) else {
                failVoice(key, "The question was too long.")
                return
            }
            heardSpeech(session)
            sendSpeech(13, on: link, try AssistantWire.asr(text, final: final))
            if final { finishQuestion(session) }
        case .responding: beginAnswer(session)
        case .answer(let text, let final):
            beginAnswer(session)
            guard session.appendAnswer(text) else {
                failVoice(key, "The answer was too long.")
                return
            }
            let question = session.live.question
            let round = session.round
            sendSpeech(
                13, on: link,
                try AssistantWire.answer(
                    sid: key.id.compact, round: round, question: question, text: text, final: final))
            if final {
                let end = sendSpeech(13, on: link, try Message(type: 12, object: [:]))
                endCompletion(.assistant(session.round), after: end)
                let now = Date()
                let answer = session.live.answer
                archive(.assistant) {
                    try await $0.saveAnswer(
                        question: question, answer: answer, session: key.id, round: round, at: now)
                }
                session.complete()
                cancelVoice(.assistant)
            }
        case .finished: endAssistant(reason: 1)
        case .caption, .dictation, .hint, .pong: break
        }
    }

    public func stopAssistant() { endAssistant(reason: 1) }

    func endAssistant(reason: Int?, error: String? = nil) {
        guard let session = assistant else { return }
        endCompletion(.assistant(session.round))
        self.assistant = nil
        cancelVoice(.assistant)
        session.close()
        if let reason {
            if session.recording { sendSpeech(13, on: session.link, try AssistantWire.control(2, 2)) }
            sendSpeech(13, on: session.link, try AssistantWire.exit(reason, error: error))
        }
        state.speech.assistant = nil
        releaseAssistant(session.audio)
        publish()
    }
}

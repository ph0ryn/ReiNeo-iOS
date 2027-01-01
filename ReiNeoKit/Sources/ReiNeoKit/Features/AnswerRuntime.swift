import Foundation

final class AnswerSession {
    enum Start { case phone, glasses, confirm, confirmed }
    let id: String
    let peer: UUID
    var link: Link
    var start: Start
    var audio: AudioSession?
    var replacing: AudioSession?
    var hints: HintBuffer
    let timeout = SessionDeadline()
    var sequence: Int?
    var segment: String?
    var userPaused = false
    var wasListening = false
    var verified = false
    var sendResume = false
    var started = false

    init(_ id: String, peer: UUID, link: Link, start: Start, streaming: Bool) {
        self.id = id
        self.peer = peer
        self.link = link
        self.start = start
        hints = HintBuffer(streaming: streaming)
    }
}

extension GlassesRuntime {
    private static let answerConfirmations = [8, 9, 10, 33, 34, 35, 36, 37]

    public func startAnswers() {
        guard answers == nil else { return }
        beginAnswers(UUID().compact, on: state.mfiVerified ? .mfi : .ble, from: .phone, code: 0)
    }

    private func beginAnswers(_ id: String, on link: Link, from origin: AnswerSession.Start, code: Int) {
        if let blocker = answersBlocker {
            if origin == .glasses {
                sendSpeech(
                    23, on: link, try AnswerWire.result(id, code: blocker.code, settings: state.answers.settings))
            }
            answerIssue(blocker.message)
            return
        }
        guard let peer = device?.peer.id else { return }
        let session = AnswerSession(id, peer: peer, link: link, start: origin, streaming: state.info.streamsAnswers)
        answers = session
        state.answers.issue = nil
        if audio?.owner?.feature == .captions || Self.answerConfirmations.contains(code) {
            let reason = Self.answerConfirmations.contains(code) ? code : 33
            if origin == .glasses {
                guard sendAnswerStart(session, try AnswerWire.result(id, code: reason, settings: state.answers.settings))
                else { return }
                session.start = .confirm
            }
            promptAnswerSwitch(session)
        } else if origin == .phone {
            requestAnswers(session)
        } else {
            activateAnswers(session)
        }
        publish()
    }

    private func promptAnswerSwitch(_ session: AnswerSession) {
        session.replacing = audio?.owner
        state.answers.confirmation = AnswerConfirmation(replacesTranslation: session.replacing?.feature == .captions)
        state.answers.phase = .confirming
        expireAnswers(session, after: .seconds(20))
    }

    private func sendAnswerStart(_ session: AnswerSession, _ message: @autoclosure () throws -> Message) -> Bool {
        guard sendSpeech(23, on: session.link, try message()) != nil else {
            endAnswers(reason: nil)
            answerIssue("Couldn’t start Conversation Assist on your glasses.")
            return false
        }
        return true
    }

    private func requestAnswers(_ session: AnswerSession) {
        guard sendAnswerStart(session, try AnswerWire.start(session.id, settings: state.answers.settings)) else {
            return
        }
        state.answers.phase = .waitingForGlasses
        expireAnswers(session, after: .seconds(10))
    }

    public func confirmAnswers(_ accepted: Bool, id: UUID) {
        guard state.answers.confirmation?.id == id else { return }
        confirmAnswers(accepted)
    }

    func confirmAnswers(_ accepted: Bool, fromPhone: Bool = true) {
        guard let session = answers, state.answers.phase == .confirming else { return }
        guard accepted, session.replacing == audio?.owner else {
            if (fromPhone || accepted) && session.start != .phone {
                sendSpeech(23, on: session.link, try AnswerWire.confirm(session.id, accepted: false))
            }
            endAnswers(reason: nil)
            return
        }
        state.answers.confirmation = nil
        if session.start == .phone {
            requestAnswers(session)
        } else {
            if !fromPhone { session.start = .confirmed }
            activateAnswers(session)
        }
        publish()
    }

    private func expireAnswers(_ session: AnswerSession, after delay: Duration) {
        let id = session.id
        session.timeout.arm(after: delay) { [weak self] in
            await self?.answerTimeout(id)
        }
    }

    func answerTimeout(_ id: String) {
        guard !Task.isCancelled, answers?.id == id else { return }
        if state.answers.phase == .confirming {
            confirmAnswers(false)
        } else {
            endAnswers(reason: 2)
            answerIssue("Conversation Assist timed out. Start a new conversation to try again.")
        }
    }

    func receiveAnswers(_ message: Message, on link: Link) throws {
        let settings = state.answers.settings
        switch try AnswerEvent(message) {
        case .start(let id, let code):
            if let answers {
                if answers.id != id {
                    sendSpeech(23, on: link, try AnswerWire.result(id, code: 4, settings: settings))
                } else if answers.started, answers.audio != nil {
                    sendSpeech(23, on: link, try AnswerWire.result(id, code: 1, settings: settings))
                }
                return
            }
            beginAnswers(id, on: link, from: .glasses, code: code)
        case .result(let id, let code):
            guard let session = answers, id == nil || session.id == id else {
                if code == 1, let id { sendSpeech(23, on: link, try CaptionWire.control(id, reason: 2)) }
                return
            }
            guard state.answers.phase == .waitingForGlasses else { return }
            session.link = link
            if code == 1 {
                session.start = .confirmed
                activateAnswers(session)
            } else if Self.answerConfirmations.contains(code) {
                session.start = .confirm
                promptAnswerSwitch(session)
            } else {
                endAnswers(reason: nil)
                answerIssue("The glasses declined Conversation Assist (code \(code)).")
            }
        case .confirmation(let id, let accepted):
            guard let session = answers, id == nil || id == session.id else {
                if accepted, let id { sendSpeech(23, on: link, try CaptionWire.control(id, reason: 2)) }
                return
            }
            guard session.start == .confirm else { return }
            confirmAnswers(accepted, fromPhone: false)
        case .pause(let id):
            if answers?.id == id { pauseAnswers(fromPhone: false) }
        case .resume(let id):
            if answers?.id == id, answers?.userPaused == false { resumeAnswers(fromPhone: false) }
        case .stop(let id):
            if answers?.id == id { endAnswers(reason: nil) }
        case .sync(let id, let paused):
            guard let session = answers, id == session.id, session.peer == device?.peer.id else {
                if paused { sendSpeech(23, on: link, try CaptionWire.control(id, reason: 2)) }
                return
            }
            if !paused {
                endAnswers(reason: nil)
            } else if state.answers.phase == .checkingSession {
                session.link = link
                session.verified = true
                resumeVerifiedAnswers()
            }
        case .audio(let id, let seq, let bytes):
            guard let session = answers, session.id == id, let key = session.audio,
                state.answers.phase == .listening, seq > (session.sequence ?? -1)
            else { return }
            session.sequence = seq
            forwardAudio(bytes, from: key)
        case .ignored: return
        }
    }

    private func activateAnswers(_ session: AnswerSession, paused: Bool = false) {
        guard let audio, session.peer == device?.peer.id else { return }
        if let blocker = answersBlocker {
            endAnswers(reason: 2)
            answerIssue(blocker.message)
            return
        }
        do {
            let start = try audio.start(.answers, approved: session.replacing)
            session.audio = start.session
            session.replacing = nil
            replacedAudio(start.ended)
            session.timeout.cancel()
            if paused {
                state.answers.phase = .paused
                audio.pause(start.session)
            } else {
                connectAnswers(session, start.session)
            }
        } catch {
            endAnswers(reason: 2)
            answerIssue("The microphone changed while starting Conversation Assist.")
        }
    }

    func connectAnswers(_ session: AnswerSession, _ key: AudioSession) {
        state.answers.phase = .connecting
        startVoice(answerPlan, for: key)
        expireAnswers(session, after: .seconds(20))
    }

    func answerEvent(_ event: VoiceEvent, _ key: AudioSession) {
        guard let session = answers, session.audio == key else { return }
        switch event {
        case .ready:
            session.timeout.cancel()
            session.hints = HintBuffer(streaming: state.info.streamsAnswers)
            session.segment = nil
            let settings = state.answers.settings
            if !session.started && session.start == .confirm {
                guard sendAnswerStart(session, try AnswerWire.confirm(session.id, accepted: true)) else { return }
            }
            if session.started || session.start == .glasses {
                guard sendAnswerStart(session, try AnswerWire.result(session.id, code: 1, settings: settings))
                else { return }
            }
            guard sendAnswerStart(session, try AnswerWire.display(session.id, seconds: settings.timeout))
            else { return }
            if session.sendResume {
                guard sendAnswerStart(session, try CaptionWire.control(session.id, reason: 9)) else { return }
            }
            session.sendResume = false
            session.started = true
            state.answers.phase = .listening
            log("Conversation Assist started listening")
            publish()
        case .hint(let hint):
            do {
                displayAnswers(try session.hints.receive(hint), session, key)
            } catch { failVoice(key, "Conversation Assist returned an invalid answer.") }
        case .finished: endAnswers(reason: 2)
        default: break
        }
    }

    private func displayAnswers(_ parts: [AnswerPart], _ session: AnswerSession, _ key: AudioSession) {
        for part in parts {
            sendSpeech(23, on: session.link, try AnswerWire.text(session.id, part))
            if part.segment != nil && session.segment == part.segment {
                state.answers.answer += part.answer
            } else {
                state.answers.question = part.question
                state.answers.answer = part.answer
                session.segment = part.segment
            }
        }
        if !parts.isEmpty { publish() }
        guard let deadline = session.hints.deadline else {
            session.timeout.cancel()
            return
        }
        if session.timeout.end != deadline {
            session.timeout.arm(at: deadline) { [weak self] in
                await self?.drainAnswers(key)
            }
        }
    }

    private func drainAnswers(_ key: AudioSession) {
        guard !Task.isCancelled, let session = answers, session.audio == key, state.answers.phase == .listening
        else { return }
        displayAnswers(session.hints.drain(now: .now), session, key)
    }

    public func pauseAnswers() { pauseAnswers(fromPhone: true) }

    private func pauseAnswers(fromPhone: Bool) {
        guard let session = answers, let key = session.audio, session.started,
            state.answers.phase != .paused
        else { return }
        session.timeout.cancel()
        session.userPaused = fromPhone
        cancelVoice(.answers)
        audio?.pause(key)
        state.answers.phase = .paused
        if fromPhone { sendSpeech(23, on: session.link, try CaptionWire.control(session.id, reason: 8)) }
        publish()
    }

    public func resumeAnswers() { resumeAnswers(fromPhone: true) }

    private func resumeAnswers(fromPhone: Bool) {
        guard let session = answers, let key = session.audio, state.answers.phase == .paused,
            answersBlocker == nil
        else { return }
        session.userPaused = false
        session.sendResume = fromPhone
        session.sequence = nil
        audio?.resume(key)
        connectAnswers(session, key)
        publish()
    }

    public func stopAnswers() {
        if state.answers.phase == .confirming { confirmAnswers(false) } else { endAnswers(reason: 2) }
    }

    func endAnswers(reason: Int?) {
        guard let session = answers else { return }
        session.timeout.cancel()
        cancelVoice(.answers)
        if let key = session.audio { audio?.end(key) }
        if let reason, device?.peer.id == session.peer, state.answers.phase != .checkingSession {
            sendSpeech(23, on: session.link, try CaptionWire.control(session.id, reason: reason))
        }
        answers = nil
        state.answers.phase = .idle
        state.answers.confirmation = nil
        state.answers.question = ""
        state.answers.answer = ""
        log("Conversation Assist ended")
        publish()
    }

    func disconnectAnswers() {
        guard let session = answers else { return }
        session.timeout.cancel()
        guard session.started else {
            endAnswers(reason: nil)
            return
        }
        if state.answers.phase != .checkingSession {
            session.wasListening = state.answers.phase == .listening
        }
        session.verified = false
        cancelVoice(.answers)
        if let key = session.audio { audio?.end(key) }
        session.audio = nil
        session.sequence = nil
        state.answers.phase = .checkingSession
        if session.link == .mfi { expireAnswers(session, after: .seconds(20)) }
    }

    func verifyAnswerPeer(_ peer: UUID) {
        guard let session = answers else { return }
        guard session.peer == peer else {
            endAnswers(reason: nil)
            return
        }
        expireAnswers(session, after: .seconds(20))
    }

    func resumeVerifiedAnswers() {
        guard let session = answers, state.answers.phase == .checkingSession, session.verified,
            session.peer == device?.peer.id, state.info.microphone != nil, state.info.model != nil,
            !state.info.capabilities.isEmpty
        else { return }
        session.sendResume = session.wasListening
        activateAnswers(session, paused: !session.wasListening)
    }
}

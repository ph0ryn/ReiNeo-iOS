import Foundation

final class TranslationSession {
    let link: Link
    var settings: CaptionSettings
    var controls = CaptionControls()
    var stream: CaptionStream
    var audio: AudioSession?
    var timeout: Task<Void, Never>?
    var flushed = false
    var userPaused = false
    var endAfterAssistant = false
    var streamIndex = 0
    var id: String { stream.sid }

    init(id: String, settings: CaptionSettings, link: Link) {
        stream = CaptionStream(sid: id)
        self.settings = settings
        self.link = link
    }
}

extension GlassesInfo {
    public var supportsTranslation: Bool {
        supports("small.aisubtitle.segment", minimum: [1, 4, 0, 0])
    }
}

extension GlassesRuntime {
    private func captionSettings(_ only: Bool) -> CaptionSettings? {
        if only {
            return state.account.voice.map {
                var settings = CaptionSettings(
                    transcribing: $0, interimText: state.speech.preferences.captionInterimText)
                settings.direction = state.speech.preferences.captionDirection
                return settings
            }
        }
        return state.speech.preferences.translation
    }

    private func translationBlocker(_ settings: CaptionSettings) -> Int? {
        guard state.connection.ready, let audio else { return 2 }
        guard state.speech.preferences.permits(captionsOnly: settings.captionsOnly) else { return 36 }
        guard state.account.email != nil, state.info.model != nil, state.info.supportsTranslation else { return 65 }
        guard state.info.microphone == true else { return 8 }
        guard settings.valid else { return 43 }
        if audio.interrupted { return 16 }
        switch audio.owner?.feature {
        case .recording: return 9
        case .teleprompter: return 10
        case .answers: return 33
        case .muse: return 38
        case nil, .lifeLog, .assistant: return nil
        default: return 49
        }
    }

    private func translationError(_ code: Int, captionsOnly: Bool) -> String {
        let feature = captionsOnly ? "live captions" : "translation"
        return switch code {
        case 2: "Connect your glasses to start \(feature)."
        case 3: "Charge your glasses before starting \(feature)."
        case 6, 7, 63, 64: "Check your connection to RayNeo, then try again."
        case 8: "Allow microphone access on your glasses."
        case 9: "Finish recording before starting \(feature)."
        case 10: "End the teleprompter before starting \(feature)."
        case 11, 28: "Open the temples of your glasses to start \(feature)."
        case 16: "Wait until the call ends to start \(feature)."
        case 33: "End Conversation Assist before starting \(feature)."
        case 36:
            captionsOnly ? "Allow Live Captions in Speech settings." : "Allow Live Translation in Speech settings."
        case 42: "The glasses haven’t confirmed support for \(feature)."
        case 43: captionsOnly ? "Choose a voice language in Settings." : "Choose a supported pair of languages."
        case 65:
            state.account.email == nil
                ? "Sign in to RayNeo to use \(feature)." : "Wait for the glasses to confirm support for \(feature)."
        default: "The glasses couldn’t start \(feature) (code \(code))."
        }
    }

    public func startTranslation(captionsOnly: Bool = false) {
        guard captions == nil else { return }
        guard let settings = captionSettings(captionsOnly) else {
            speechIssue(translationError(43, captionsOnly: true))
            return
        }
        if let code = translationBlocker(settings) {
            speechIssue(translationError(code, captionsOnly: captionsOnly))
            return
        }
        let session = TranslationSession(
            id: UUID().compact, settings: settings, link: state.mfiVerified ? .mfi : .ble)
        captions = session
        state.speech.issue = nil
        state.speech.translation = LiveTranslation(id: session.id, settings: settings, phase: .waitingForGlasses)
        requestTranslation(session)
        publish()
    }

    private func requestTranslation(_ session: TranslationSession) {
        let id = session.id
        let settings = session.settings
        sendSpeech(19, on: session.link, try CaptionWire.start(id, settings: settings))
        session.timeout?.cancel()
        session.timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            await self?.translationStartExpired(id)
        }
    }

    private func translationStartExpired(_ id: String) {
        guard captions?.id == id, captions?.audio == nil else { return }
        endTranslation(reason: 2)
        speechIssue("The glasses didn’t confirm the start of the session.")
    }

    func receiveCaption(_ message: Message, on link: Link) throws {
        switch message.type {
        case 161...164:
            try receiveCaptionSetup(message, on: link)
            return
        case 13, 20, 21, 23, 26:
            try handleCaptionControl(message, on: link)
            return
        default: break
        }
        let event = try CaptionEvent(message)
        switch event {
        case .start(let id, let only):
            if let captions {
                let code =
                    captions.id == id && captions.audio != nil && captions.settings.captionsOnly == only ? 1 : 49
                sendSpeech(19, on: link, try CaptionWire.startResponse(id, code: code, settings: captions.settings))
                return
            }
            guard let settings = captionSettings(only) else {
                sendSpeech(
                    19, on: link,
                    try CaptionWire.startResponse(id, code: 43, settings: state.speech.preferences.translation))
                speechIssue(translationError(43, captionsOnly: true))
                return
            }
            if let code = translationBlocker(settings) {
                sendSpeech(19, on: link, try CaptionWire.startResponse(id, code: code, settings: settings))
                speechIssue(translationError(code, captionsOnly: only))
                return
            }
            let session = TranslationSession(id: id, settings: settings, link: link)
            guard activateTranslation(session) else {
                sendSpeech(19, on: link, try CaptionWire.startResponse(id, code: 49, settings: settings))
                return
            }
            sendSpeech(19, on: link, try CaptionWire.startResponse(id, code: 1, settings: settings))
        case .result(let id, let code):
            guard let session = captions, session.audio == nil, session.id == id else { return }
            if code == 42 && !session.flushed {
                session.flushed = true
                announceCapabilities()
                requestTranslation(session)
                return
            }
            guard code == 1 else {
                endTranslation(reason: nil)
                speechIssue(translationError(code, captionsOnly: session.settings.captionsOnly))
                return
            }
            if let blocked = translationBlocker(session.settings) {
                endTranslation(reason: 6)
                speechIssue(translationError(blocked, captionsOnly: session.settings.captionsOnly))
            } else if !activateTranslation(session) {
                endTranslation(reason: 6)
                speechIssue(translationError(49, captionsOnly: session.settings.captionsOnly))
            }
        case .pause(let id):
            if captions?.id == id { pauseTranslation(fromPhone: false) }
        case .resume(let id):
            if captions?.id == id, captions?.userPaused == false { resumeTranslation(fromPhone: false) }
        case .stop(let id):
            if captions?.id == id { endTranslation(reason: nil) }
        case .audio:
            guard let session = captions, let owner = session.audio,
                let packet = session.stream.accept(event)
            else { return }
            forwardAudio(packet, from: owner)
        case .ignored: break
        }
    }

    private func activateTranslation(_ session: TranslationSession) -> Bool {
        guard let audio else { return false }
        do {
            let start = try audio.start(.captions)
            replacedAudio(start.ended)
            session.timeout?.cancel()
            session.audio = start.session
            lastCaptionPackets = nil
            captions = session
            state.speech.issue = nil
            state.speech.translation = LiveTranslation(
                id: session.id, settings: session.settings, phase: .connecting)
            startVoice(.translation(session.settings), for: start.session)
            return true
        } catch { return false }
    }

    func translationEvent(_ event: VoiceEvent, _ session: AudioSession) {
        guard let captions, session == captions.audio else { return }
        switch event {
        case .ready:
            captions.streamIndex += 1
            state.speech.translation?.phase = .live
        case .finished: endTranslation(reason: 2)
        case .caption(let incoming):
            let settings = captions.settings
            let complete = incoming.isComplete(captionsOnly: settings.captionsOnly)
            guard settings.interimText || complete else { return }
            do {
                // A new service connection can restart round numbering in the same glasses session.
                guard !incoming.round.isEmpty else { throw VoiceFailure.badReply }
                let line = CaptionLine(
                    round: "\(captions.streamIndex)-\(incoming.round)", original: incoming.original,
                    translation: settings.captionsOnly ? "" : incoming.translation, final: complete,
                    label: incoming.label)
                guard
                    let message = try captions.stream.render(
                        line, bilingual: settings.bilingual, captionsOnly: settings.captionsOnly)
                else { return }
                sendSpeech(19, on: captions.link, message)
                state.speech.translation?.line = line
                if line.final {
                    let now = Date()
                    archive { try await $0.saveCaption(line, to: session.id, settings: settings, at: now) }
                }
            } catch { failVoice(session, "The translation service returned an invalid caption.") }
        default: break
        }
    }

    public func pauseTranslation() { pauseTranslation(fromPhone: true) }
    public func resumeTranslation() { resumeTranslation(fromPhone: true) }
    public func stopTranslation() { endTranslation(reason: 2) }

    func pauseTranslation(fromPhone: Bool) {
        guard let captions, let session = captions.audio, !captions.endAfterAssistant,
            state.speech.translation?.phase != .paused
        else { return }
        captions.userPaused = fromPhone
        audio?.pause(session)
        cancelVoice(.captions)
        if assistant?.shared == true { endAssistant(reason: 1) }
        state.speech.translation?.phase = .paused
        if fromPhone { sendSpeech(19, on: captions.link, try CaptionWire.control(captions.id, reason: 8)) }
        publish()
    }

    private func resumeTranslation(fromPhone: Bool) {
        guard let captions, let session = captions.audio, !captions.endAfterAssistant,
            state.speech.translation?.phase == .paused
        else { return }
        captions.userPaused = false
        audio?.resume(session)
        state.speech.translation?.phase = .connecting
        state.speech.translation?.line = nil
        if fromPhone { sendSpeech(19, on: captions.link, try CaptionWire.control(captions.id, reason: 9)) }
        startVoice(.translation(captions.settings), for: session)
        publish()
    }

    func endTranslation(reason: Int?) {
        guard let session = captions else { return }
        self.captions = nil
        session.timeout?.cancel()
        cancelVoice(.captions)
        if let owner = session.audio {
            lastCaptionPackets = (session.id, session.stream.packetCount)
            if audio?.owner == owner && assistant?.shared == true {
                endAssistant(reason: reason != nil || assistant?.link != session.link ? 1 : nil)
            }
            audio?.end(owner)
        }
        if let reason { sendSpeech(19, on: session.link, try CaptionWire.control(session.id, reason: reason)) }
        state.speech.translation = nil
        publish()
    }
}

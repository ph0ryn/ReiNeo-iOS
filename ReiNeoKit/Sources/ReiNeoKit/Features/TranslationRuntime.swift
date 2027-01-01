import Foundation

final class TranslationSession {
    let link: Link
    private(set) var live: LiveTranslation
    private(set) var audio: AudioSession?
    private var stream: CaptionStream
    private var controls = CaptionControls()
    private let timeout = SessionDeadline()
    private var flushed = false
    private var userPaused = false
    private var streamIndex = 0

    var id: String { live.id }
    var settings: CaptionSettings { live.settings }
    var packetCount: Int { stream.packetCount }
    var endAfterAssistant: Bool { live.phase == .unavailable }

    init(id: String, settings: CaptionSettings, link: Link) {
        stream = CaptionStream(sid: id)
        live = LiveTranslation(id: id, settings: settings, phase: .waitingForGlasses)
        self.link = link
    }

    func waitForGlasses(in runtime: GlassesRuntime) {
        timeout.arm(after: .seconds(10)) { [weak runtime, id] in
            await runtime?.translationStartExpired(id)
        }
    }

    func shouldRefreshCapabilities(_ code: Int) -> Bool {
        guard code == 42, !flushed else { return false }
        flushed = true
        return true
    }

    func activate(_ session: AudioSession) {
        timeout.cancel()
        audio = session
        live.phase = .connecting
    }

    func serviceReady() {
        streamIndex += 1
        live.phase = .live
    }

    func reconnect() { live.phase = .reconnecting }
    func loseService() { live.phase = .unavailable }
    func accept(_ event: CaptionEvent) -> Data? { stream.accept(event) }

    func render(_ incoming: CaptionLine) throws -> (CaptionLine, Data)? {
        let complete = incoming.isComplete(captionsOnly: settings.captionsOnly)
        guard settings.interimText || complete else { return nil }
        // A new service connection can restart round numbering in the same glasses session.
        guard !incoming.round.isEmpty else { throw VoiceFailure.badReply }
        let line = CaptionLine(
            round: "\(streamIndex)-\(incoming.round)", original: incoming.original,
            translation: settings.captionsOnly ? "" : incoming.translation, final: complete,
            label: incoming.label)
        guard
            let message = try stream.render(
                line, bilingual: settings.bilingual, captionsOnly: settings.captionsOnly)
        else { return nil }
        live.line = line
        return (line, message)
    }

    func apply(_ type: UInt32, _ fields: [String: Any]) throws -> (response: Message?, restart: Bool) {
        let previous = settings
        let response = try controls.receive(type, fields, sid: id, settings: &live.settings)
        guard previous != settings, live.phase != .paused, !endAfterAssistant else {
            return (response, false)
        }
        live.phase = .connecting
        live.line = nil
        return (response, true)
    }

    func pause(fromPhone: Bool) -> AudioSession? {
        guard let audio, live.phase != .paused, !endAfterAssistant else { return nil }
        userPaused = fromPhone
        live.phase = .paused
        return audio
    }

    func resume(fromPhone: Bool) -> AudioSession? {
        guard let audio, live.phase == .paused, fromPhone || !userPaused else { return nil }
        userPaused = false
        live.phase = .connecting
        live.line = nil
        return audio
    }

    func close() { timeout.cancel() }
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
        guard state.account.email != nil, state.info.model != nil, state.info.supportsTranslation else { return 65 }
        guard state.info.microphone == true else { return 8 }
        guard settings.valid else { return 43 }
        do {
            _ = try audio.allocation(for: .captions)
            return nil
        } catch {
            switch error {
            case .inUse(.recording): return 9
            case .inUse(.teleprompter): return 10
            case .inUse(.answers): return 33
            case .inUse(.muse): return 38
            default: return 49
            }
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
        case 36: "Your glasses declined the request to start \(feature)."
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
        state.speech.translation = session.live
        requestTranslation(session)
        publish()
    }

    private func requestTranslation(_ session: TranslationSession) {
        guard sendSpeech(19, on: session.link, try CaptionWire.start(session.id, settings: session.settings)) != nil
        else { return translationStartFailed() }
        session.waitForGlasses(in: self)
    }

    private func translationStartFailed() {
        endTranslation(reason: nil)
        speechIssue("Couldn’t start translation or captions on your glasses.")
    }

    fileprivate func translationStartExpired(_ id: String) {
        guard !Task.isCancelled, captions?.id == id, captions?.audio == nil else { return }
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
            guard sendSpeech(19, on: link, try CaptionWire.startResponse(id, code: 1, settings: settings)) != nil
            else { return translationStartFailed() }
        case .result(let id, let code):
            guard let session = captions, session.audio == nil, session.id == id else { return }
            if session.shouldRefreshCapabilities(code) {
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
            if captions?.id == id { resumeTranslation(fromPhone: false) }
        case .stop(let id):
            if captions?.id == id { endTranslation(reason: nil) }
        case .audio:
            guard let session = captions, let owner = session.audio,
                let packet = session.accept(event)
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
            session.activate(start.session)
            lastCaptionPackets = nil
            captions = session
            state.speech.issue = nil
            state.speech.translation = session.live
            startVoice(.translation(session.settings), for: start.session)
            return true
        } catch { return false }
    }

    func translationEvent(_ event: VoiceEvent, _ session: AudioSession) {
        guard let captions, session == captions.audio else { return }
        switch event {
        case .ready:
            captions.serviceReady()
            state.speech.translation = captions.live
            publish()
        case .finished: endTranslation(reason: 2)
        case .caption(let incoming):
            let settings = captions.settings
            do {
                guard let (line, message) = try captions.render(incoming) else { return }
                send(19, message, on: captions.link)
                state.speech.translation = captions.live
                publish()
                if line.final {
                    let now = Date()
                    archive(settings.captionsOnly ? .captions : .translation) {
                        try await $0.saveCaption(line, to: session.id, settings: settings, at: now)
                    }
                }
            } catch { failVoice(session, "The translation service returned an invalid caption.") }
        default: break
        }
    }

    public func pauseTranslation() { pauseTranslation(fromPhone: true) }
    public func resumeTranslation() { resumeTranslation(fromPhone: true) }
    public func stopTranslation() { endTranslation(reason: 2) }

    func pauseTranslation(fromPhone: Bool) {
        guard let captions, let session = captions.pause(fromPhone: fromPhone) else { return }
        state.speech.translation = captions.live
        pauseAudioSource(session)
        cancelVoice(.captions)
        if fromPhone { sendSpeech(19, on: captions.link, try CaptionWire.control(captions.id, reason: 8)) }
        publish()
    }

    private func resumeTranslation(fromPhone: Bool) {
        guard let captions, let session = captions.resume(fromPhone: fromPhone) else { return }
        audio?.resume(session)
        state.speech.translation = captions.live
        if fromPhone, sendSpeech(19, on: captions.link, try CaptionWire.control(captions.id, reason: 9)) == nil {
            return translationStartFailed()
        }
        startVoice(.translation(captions.settings), for: session)
        publish()
    }

    func endTranslation(reason: Int?) {
        guard let session = captions else { return }
        self.captions = nil
        session.close()
        cancelVoice(.captions)
        if let owner = session.audio {
            lastCaptionPackets = (session.id, session.packetCount)
            releaseAudioSource(owner, silentOn: reason == nil ? session.link : nil)
        }
        if let reason { sendSpeech(19, on: session.link, try CaptionWire.control(session.id, reason: reason)) }
        state.speech.translation = nil
        publish()
    }
}

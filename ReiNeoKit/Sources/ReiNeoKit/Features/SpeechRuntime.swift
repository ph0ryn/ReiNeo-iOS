import Foundation

public struct SpeechPreferences: Codable, Sendable, Equatable {
    public var allowTranslation = false
    public var allowCaptions = false
    public var captionInterimText = true
    public var captionDirection: PickupDirection = .around
    public var allowAssistant = false
    public var translation = CaptionSettings()
    fileprivate var authorizedGlasses: UUID?
    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        allowTranslation = try values.decode(Bool.self, forKey: .allowTranslation)
        allowAssistant = try values.decode(Bool.self, forKey: .allowAssistant)
        translation = try values.decode(CaptionSettings.self, forKey: .translation)
        allowCaptions = try values.decodeIfPresent(Bool.self, forKey: .allowCaptions) ?? false
        captionInterimText = try values.decodeIfPresent(Bool.self, forKey: .captionInterimText) ?? true
        captionDirection = try values.decodeIfPresent(PickupDirection.self, forKey: .captionDirection) ?? .around
        authorizedGlasses = try values.decodeIfPresent(UUID.self, forKey: .authorizedGlasses)
    }

    func permits(captionsOnly: Bool) -> Bool { captionsOnly ? allowCaptions : allowTranslation }

    fileprivate var usesCloudAudio: Bool { allowAssistant || allowCaptions || allowTranslation }

    fileprivate mutating func revoke() {
        authorizedGlasses = nil
        allowTranslation = false
        allowCaptions = false
        allowAssistant = false
    }
}

public struct LiveTranslation: Sendable, Equatable, Identifiable {
    public enum Phase: Sendable, Equatable {
        case waitingForGlasses, connecting, live, reconnecting, paused, unavailable
    }
    public let id: String
    public internal(set) var settings: CaptionSettings
    public internal(set) var phase: Phase
    public internal(set) var line: CaptionLine?
}

public struct LiveAssistant: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case connecting, listening, thinking, responding, complete, reconnecting
    }
    public let shared: Bool
    public let language: String
    public internal(set) var phase: Phase = .connecting
    public internal(set) var question = ""
    public internal(set) var answer = ""
}

public struct SpeechState: Sendable, Equatable {
    public internal(set) var setup = CaptionSetup()
    public internal(set) var preferences = SpeechPreferences()
    public internal(set) var translation: LiveTranslation?
    public internal(set) var assistant: LiveAssistant?
    public internal(set) var issue: String?
}

extension GlassesRuntime {
    private static let speechKey = "speech.preferences"

    func restoreSpeech() {
        guard let data = defaults.data(forKey: Self.speechKey) else { return }
        do {
            var settings = try JSONDecoder().decode(SpeechPreferences.self, from: data)
            guard settings.translation.valid, !settings.translation.captionsOnly else { throw WireError.malformed }
            if registeredPeer == nil || settings.authorizedGlasses != registeredPeer {
                settings.revoke()
            }
            state.speech.preferences = settings
        } catch { speechIssue("Review speech settings before using the glasses microphone.") }
    }

    func revokeSpeechPermission() {
        var settings = state.speech.preferences
        guard settings.usesCloudAudio else { return }
        settings.revoke()
        updateSpeech(settings)
    }

    public func updateSpeech(_ choices: SpeechPreferences) {
        var preferences = choices
        guard preferences.translation.valid, !preferences.translation.captionsOnly else {
            speechIssue("Choose two different languages.")
            return
        }
        let previous = state.speech.preferences
        let granting =
            preferences.allowTranslation && !previous.allowTranslation
            || preferences.allowAssistant && !previous.allowAssistant
            || preferences.allowCaptions && !previous.allowCaptions
        if granting {
            guard let peer = registeredPeer, peer == device?.peer.id, state.connection.ready,
                state.account.email != nil
            else {
                speechIssue("Connect your glasses and sign in to RayNeo to allow live audio.")
                return
            }
            preferences.authorizedGlasses = peer
        } else {
            preferences.authorizedGlasses = preferences.usesCloudAudio ? previous.authorizedGlasses : nil
        }
        do {
            let data = try JSONEncoder().encode(preferences)
            defaults.set(data, forKey: Self.speechKey)
        } catch {
            speechIssue("Couldn’t save your speech settings.")
            return
        }
        state.speech.preferences = preferences
        state.speech.issue = nil
        if !preferences.allowAssistant {
            cancelWake(.assistant)
            stopAssistant()
        }
        wakes.removeAll {
            $0.feature == .captions && !preferences.permits(captionsOnly: $0.captionsOnly)
        }
        if let captions, !preferences.permits(captionsOnly: captions.settings.captionsOnly) {
            stopTranslation()
        }
        announceCapabilities()
        publish()
    }

    func speechIssue(_ message: String) {
        state.speech.issue = message
        log(message)
        publish()
    }

    public func dismissSpeechIssue() {
        state.speech.issue = nil
        publish()
    }

    var speechCapabilities: [String: String] {
        guard state.account.email != nil else { return [:] }
        var capabilities: [String: String] = [:]
        if state.speech.preferences.allowTranslation || state.speech.preferences.allowCaptions {
            capabilities["app.aisubtitle.segment"] = "1.4.0.0"
        }
        if state.answers.permitted { capabilities["app.conversationassist.main"] = "1.0.0.1" }
        return capabilities
    }

    @discardableResult
    func sendSpeech(_ bus: UInt8, on link: Link, _ packet: @autoclosure () throws -> Message) -> UInt16? {
        do {
            let bytes = try packet().encoded
            guard bytes.count <= 65531 else { throw WireError.tooLarge }
            return send(bus, bytes, on: link)
        } catch {
            speechIssue("Couldn’t send a speech update to the glasses.")
            return nil
        }
    }

    func startVoice(
        _ plan: VoicePlan, for session: AudioSession, attempt: VoiceJob.Attempt = .initial,
        feed detached: AudioFeed? = nil
    ) {
        guard let feed = detached ?? audio?.feed(session), let model = state.info.model else { return }
        cancelVoice(session.feature)
        voices[session.feature] = VoiceJob(
            plan, session: session, attempt: attempt, model: model, feed: feed, runtime: self)
    }

    func cancelVoice(_ feature: AudioFeature) {
        voices.removeValue(forKey: feature)?.cancel()
    }

    private func currentVoice(_ session: AudioSession, _ id: UUID) -> VoiceJob? {
        guard let job = voices[session.feature], job.id == id, job.session == session,
            device?.id == session.connection,
            audio?.current(session.feature) == session || museVoice?.session == session || lifeLog?.audio == session
        else { return nil }
        return job
    }

    func receiveVoice(_ event: VoiceEvent, for session: AudioSession, job id: UUID) {
        guard let job = currentVoice(session, id), job.accept(event) else { return }
        switch session.feature {
        case .assistant: assistantEvent(event, session)
        case .captions: translationEvent(event, session)
        case .teleprompter: promptVoice(event, session)
        case .lifeLog: lifeLogEvent(event, session)
        case .answers: answerEvent(event, session)
        case .muse: museVoiceEvent(event, session)
        default: return
        }
        publish()
    }

    func voiceFailed(_ error: Error, _ session: AudioSession, _ id: UUID) {
        guard let job = currentVoice(session, id), let audio else { return }
        if session.feature == .muse {
            endMuseVoice(MuseVoiceStatus(error))
            return
        }
        if let attempt = job.retry(after: error) {
            // Discard the previous service's queue without disturbing another subscriber.
            audio.stopListening(session)
            audio.listen(session)
            if session.feature == .teleprompter {
                state.prompt.listening = false
            } else if session.feature == .answers {
                state.answers.phase = .reconnecting
            } else if session.feature == .captions {
                captions?.reconnect()
                state.speech.translation = captions?.live
            } else {
                assistant?.reconnect()
                state.speech.assistant = assistant?.live
            }
            startVoice(job.plan, for: session, attempt: attempt)
            publish()
            return
        }
        let message =
            (error as? VoiceFailure)?.localizedDescription ?? (error as? CloudError)?.localizedDescription
            ?? (error is AudioFeed.FeedError
                ? "The voice service couldn’t keep up with the microphone."
                : VoiceFailure.badReply.localizedDescription)
        failVoice(session, message)
    }

    func forwardAudio(
        _ bytes: Data, from source: AudioSession, shareWithAssistant: Bool = true,
        activity: VoiceActivity? = nil
    ) {
        let failed =
            audio?.forward(bytes, from: source, shareWithAssistant: shareWithAssistant, activity: activity) ?? []
        for session in failed where audio?.current(session.feature) == session {
            failVoice(session, "Audio was interrupted because the voice service couldn’t keep up.")
        }
    }

    func failVoice(_ session: AudioSession, _ message: String) {
        switch session.feature {
        case .captions:
            if audio?.sharedInput(of: .assistant) == session {
                // The glasses are still streaming. Keep the input until the assistant has finished.
                audio?.stopListening(session)
                cancelVoice(.captions)
                captions?.loseService()
                state.speech.translation = captions?.live
            } else {
                endTranslation(reason: 7)
            }
        case .assistant: endAssistant(reason: 3, error: message)
        case .answers:
            endAnswers(reason: 7)
            answerIssue(message)
            return
        case .teleprompter: stopScript()
        case .muse:
            endMuseVoice(.invalid)
            return
        case .lifeLog:
            endLifeLog(notify: true)
            lifeLogIssue(message)
            return
        default: break
        }
        speechIssue(message)
    }

    func replacedAudio(_ sessions: [AudioSession]) {
        for session in sessions {
            switch session.feature {
            case .assistant: endAssistant(reason: 1)
            case .captions: endTranslation(reason: 6)
            case .lifeLog: endLifeLog(notify: true)
            default: break
            }
        }
    }

    func pauseAudioSource(_ owner: AudioSession) {
        audio?.pause(owner)
        if audio?.sharedInput(of: .assistant) == owner { endAssistant(reason: 1) }
    }

    func releaseAudioSource(_ owner: AudioSession, silentOn link: Link? = nil) {
        guard let ended = audio?.end(owner), let assistant, ended.contains(assistant.audio) else { return }
        endAssistant(reason: assistant.link == link ? nil : 1)
    }

    func releaseAssistant(_ key: AudioSession) {
        let source = audio?.sharedInput(of: .assistant)
        audio?.end(key)
        if let source, captions?.audio == source, captions?.endAfterAssistant == true {
            endTranslation(reason: 7)
        }
    }

    func stopCloudSpeech() {
        endMuseVoice(.invalid)
        endRewind(.unavailable)
        endAnswers(reason: 14)
        endLifeLog(notify: true)
        cancelLifeLogChange()
        if state.prompt.mode == .followSpeech { stopScript() }
        endAssistant(reason: 1)
        endTranslation(reason: 2)
    }

    func disconnectSpeech(on link: Link? = nil) {
        func lost(_ route: Link?) -> Bool { link == nil || route == link }

        // Revoke every input first on a full disconnect. With one link left, the
        // owner can still need to close an assistant on that surviving link.
        if link == nil { audio?.close() }
        if lost(museVoice?.source.link) { endMuseVoice() }
        if lost(rewind?.link) { endRewind() }
        if lost(answers?.link) { disconnectAnswers() }
        if lost(lifeLog?.link) { endLifeLog(notify: false) }
        if lost(captions?.link) { endTranslation(reason: nil) }
        if lost(assistant?.link) { endAssistant(reason: nil) }
        if lost(recording?.link) { interruptRecording() }
        if lost(prompter?.link) { disconnectPrompt() }
        guard link == nil else { return }
        for job in completions.keys { endCompletion(job) }
        cancelLifeLogChange()
        lastCaptionPackets = nil
        state.speech.setup = CaptionSetup()
        finishInventoryCheck(.idle)
        audio = nil
    }
}

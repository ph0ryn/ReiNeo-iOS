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

struct VoiceJob {
    let session: AudioSession
    let id: UUID
    let attempt: Int
    let plan: VoicePlan
    let task: Task<Void, Never>
    var ready = false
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
        announceSpeech()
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

    func announceSpeech() {
        guard state.connection.ready else { return }
        do { send(6, try CapabilityPacket.update(speechCapabilities).encoded()) } catch {
            speechIssue("Couldn’t announce translation support.")
        }
    }

    func scheduleSpeechAnnouncement(_ id: UUID) {
        speechAnnouncement?.cancel()
        speechAnnouncement = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
            await self?.announceIfRegistered(id)
        }
    }

    private func announceIfRegistered(_ id: UUID) {
        guard device?.id == id, !speechCapabilities.isEmpty else { return }
        announceSpeech()
    }

    func sendSpeech(_ bus: UInt8, on link: Link, _ packet: @autoclosure () throws -> Message) {
        do {
            let bytes = try packet().encoded
            guard bytes.count <= 65531 else { throw WireError.tooLarge }
            send(bus, bytes, on: link)
        } catch { speechIssue("Couldn’t send a speech update to the glasses.") }
    }

    func startVoice(_ plan: VoicePlan, for session: AudioSession, attempt: Int = 0) {
        guard let feed = audio?.feed(session), let model = state.info.model else { return }
        cancelVoice(session.feature)
        let id = UUID()
        let task = Task { [weak self, voice] in
            do {
                if attempt > 0 { try await Task.sleep(for: .milliseconds(attempt == 1 ? 600 : 1800)) }
                try Task.checkCancellation()
                try await voice.run(plan, model, feed) { [weak self] event in
                    await self?.receiveVoice(event, for: session, job: id)
                }
                if !Task.isCancelled { await self?.voiceFailed(VoiceFailure.disconnected, session, id) }
            } catch {
                guard !Task.isCancelled else { return }
                await self?.voiceFailed(error, session, id)
            }
        }
        voices[session.feature] = VoiceJob(session: session, id: id, attempt: attempt, plan: plan, task: task)
    }

    func cancelVoice(_ feature: AudioFeature) {
        voices.removeValue(forKey: feature)?.task.cancel()
    }

    private func currentVoice(_ session: AudioSession, _ id: UUID) -> VoiceJob? {
        guard let job = voices[session.feature], job.id == id, job.session == session,
            device?.id == session.connection, audio?.current(session.feature) == session
        else { return nil }
        return job
    }

    private func receiveVoice(_ event: VoiceEvent, for session: AudioSession, job id: UUID) {
        guard let job = currentVoice(session, id) else { return }
        if event == .ready {
            guard !job.ready else { return }
            voices[session.feature]?.ready = true
        } else if !job.ready {
            return
        }
        switch session.feature {
        case .assistant: assistantEvent(event, session)
        case .captions: translationEvent(event, session)
        case .teleprompter: promptVoice(event, session)
        case .lifeLog: lifeLogEvent(event, session)
        case .answers: answerEvent(event, session)
        default: return
        }
        publish()
    }

    private func voiceFailed(_ error: Error, _ session: AudioSession, _ id: UUID) {
        guard let job = currentVoice(session, id), let audio else { return }
        let failure = error as? VoiceFailure
        let cloudError = error as? CloudError
        let transient = failure == .disconnected || failure == .timedOut || cloudError == .serviceUnavailable
        let canRetry =
            session.feature == .captions || session.feature == .teleprompter || session.feature == .answers
            || (session.feature == .assistant && !job.ready)
        if transient, canRetry, job.attempt < 2 {
            // Discard the previous service's queue without disturbing another subscriber.
            audio.stopListening(session)
            audio.listen(session)
            if session.feature == .teleprompter {
                state.prompt.listening = false
            } else if session.feature == .answers {
                state.answers.phase = .reconnecting
            } else if session.feature == .captions {
                state.speech.translation?.phase = .reconnecting
            } else {
                state.speech.assistant?.phase = .reconnecting
            }
            startVoice(job.plan, for: session, attempt: job.attempt + 1)
            publish()
            return
        }
        let message =
            failure?.localizedDescription ?? cloudError?.localizedDescription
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
            if audio?.current(.assistant) != nil, audio?.owner == session {
                // The glasses are still streaming. Keep the input until the assistant has finished.
                audio?.stopListening(session)
                cancelVoice(.captions)
                state.speech.translation?.phase = .unavailable
                captions?.endAfterAssistant = true
            } else {
                endTranslation(reason: 7)
            }
        case .assistant: endAssistant(reason: 3, error: message)
        case .answers:
            endAnswers(reason: 7)
            answerIssue(message)
            return
        case .teleprompter: stopScript()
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

    func stopCloudSpeech(notify: Bool) {
        endRewind(notify ? .unavailable : nil)
        if notify { endAnswers(reason: 14) } else { disconnectAnswers() }
        endLifeLog(notify: notify)
        cancelLifeLogChange()
        if notify && state.prompt.mode == .followSpeech { stopScript() }
        endAssistant(reason: notify ? 1 : nil)
        endTranslation(reason: notify ? 2 : nil)
    }

    func stopSpeech(on link: Link) {
        if rewind?.link == link { endRewind() }
        if answers?.link == link { disconnectAnswers() }
        if lifeLog?.link == link { endLifeLog(notify: false) }
        if assistant?.link == link { endAssistant(reason: nil) }
        if captions?.link == link { endTranslation(reason: nil) }
    }
}

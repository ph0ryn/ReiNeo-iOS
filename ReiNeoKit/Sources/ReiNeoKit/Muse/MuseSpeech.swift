import Foundation

/// A single turn can outlive the microphone reservation while ASR finalizes its last line.
final class MuseSpeech {
    struct Source: Equatable {
        let turn: UInt32
        let legacy: Bool
        let link: Link

        func sameChannel(_ other: Source) -> Bool { legacy == other.legacy && link == other.link }
    }

    let source: Source
    let session: AudioSession
    let language: String
    let feed: AudioFeed
    let deadline = ContinuousClock.now.advanced(by: .seconds(210))
    var window: MuseAudioWindow
    var transcript = MuseTranscript()
    var recorded: [Data] = []
    var inputEnded = false
    var replay: Task<Void, Never>?
    var expiry: Task<Void, Never>?
    var settle: Task<Void, Never>?

    init(_ source: Source, _ session: AudioSession, _ language: String, _ feed: AudioFeed) {
        self.source = source
        self.session = session
        self.language = language
        self.feed = feed
        window = MuseAudioWindow(legacy: source.legacy)
    }

    func stop() {
        expiry?.cancel()
        settle?.cancel()
        replay?.cancel()
        feed.close()
    }

    deinit { stop() }
}

extension GlassesRuntime {
    static let museVoiceKey = "muse.voiceGlasses"

    public func allowMuseVoice(_ enabled: Bool) {
        defer { publish() }
        if enabled {
            guard let peer = registeredPeer, device?.peer.id == peer, museLink != nil,
                state.muse.allowed, state.account.email != nil
            else {
                state.muse.voiceIssue = "Sign in to RayNeo and connect Muse first."
                return
            }
            defaults.set(peer.uuidString, forKey: Self.museVoiceKey)
        } else {
            defaults.removeObject(forKey: Self.museVoiceKey)
            endMuseVoice(.invalid)
        }
        state.muse.voiceAllowed = enabled
        state.muse.voiceIssue = nil
    }

    public func stopMuseVoice() { endMuseVoice(.invalid) }

    func receiveMuseVoice(_ message: Muse, legacy: Bool, on link: Link) {
        guard museLink != nil, case .voice(let turn, let index, let flag, let bytes) = message else { return }
        let source = MuseSpeech.Source(turn: turn, legacy: legacy, link: link)
        if flag == 4 {
            if museVoice?.source == source { endMuseVoice() }
            if rejectedMuseVoice?.0 == source { rejectedMuseVoice = nil }
            return
        }
        if flag == 1 {
            if !legacy && museVoice?.source == source { return }
            endMuseVoice()
            rejectedMuseVoice = nil
            guard let session = beginMuseVoice(source) else { return }
            if !legacy {
                startVoice(.recognition(session.language), for: session.session)
                timeMuseVoice(session, after: .seconds(12))
            }
        }

        guard let speech = museVoice, speech.source == source else {
            if let previous = museVoice?.source, legacy && source.sameChannel(previous) {
                endMuseVoice()
            }
            if flag == 2 {
                let status = rejectedMuseVoice?.0 == source ? rejectedMuseVoice?.1 : nil
                sendMuseRecognition(source, status ?? .invalid)
                if rejectedMuseVoice?.0 == source { rejectedMuseVoice = nil }
            }
            return
        }
        guard !speech.inputEnded else { return }
        do {
            switch flag {
            case 1, 0:
                let ordered = try speech.window.add(index, bytes)
                for frame in ordered {
                    guard speech.feed.send(frame, at: .now) else { throw MuseVoiceStatus.invalid }
                }
                if legacy || voices[.muse]?.ready == true { timeMuseVoice(speech, after: .seconds(15)) }
            case 2:
                speech.inputEnded = true
                speech.recorded = try speech.window.finish(total: index)
                guard audio?.releaseInput(speech.session) == true else { throw MuseVoiceStatus.invalid }
                beginCompletion(.muse(speech.session.id))
                state.muse.voice = .transcribing
                if legacy {
                    timeMuseVoice(speech, after: .seconds(12))
                    startVoice(.recognition(speech.language), for: speech.session, feed: speech.feed)
                } else {
                    if voices[.muse]?.ready == true { timeMuseVoice(speech, after: .seconds(15)) }
                    settleMuseVoice(speech, updated: false)
                }
            default: break
            }
        } catch { endMuseVoice(MuseVoiceStatus(error)) }
    }

    private func beginMuseVoice(_ source: MuseSpeech.Source) -> MuseSpeech? {
        guard state.muse.voiceAllowed else {
            rejectedMuseVoice = (source, .invalid)
            return nil
        }
        guard state.account.email != nil, let language = state.account.voice,
            state.info.model != nil, state.info.microphone == true, let audio
        else {
            rejectedMuseVoice = (source, .service)
            state.muse.voiceIssue = "Check your RayNeo account, voice language and microphone settings."
            return nil
        }
        guard state.muse.online != false else {
            rejectedMuseVoice = (source, .network)
            state.muse.voiceIssue = "Connect your iPhone to the internet to use voice input."
            return nil
        }
        do {
            let key = try audio.start(.muse).session
            guard let feed = audio.feed(key) else {
                audio.end(key)
                throw AudioConflict.noSource
            }
            let speech = MuseSpeech(source, key, language, feed)
            state.muse.voice = .listening
            state.muse.voiceIssue = nil
            museVoice = speech
            return speech
        } catch {
            rejectedMuseVoice = (source, .invalid)
            state.muse.voiceIssue = "The microphone is in use. Try again when it’s free."
            return nil
        }
    }

    func museVoiceEvent(_ event: VoiceEvent, _ session: AudioSession) {
        guard let speech = museVoice, speech.session == session else { return }
        switch event {
        case .ready:
            if speech.source.legacy {
                replayMuseVoice(speech)
            } else {
                timeMuseVoice(speech, after: .seconds(15))
            }
        case .transcript(let text, let final):
            do { try speech.transcript.accept(text, final: final) } catch {
                endMuseVoice(MuseVoiceStatus(error))
                return
            }
            if speech.inputEnded && speech.replay == nil { settleMuseVoice(speech, updated: true) }
        case .finished:
            guard speech.inputEnded && speech.replay == nil else {
                endMuseVoice(.invalid)
                return
            }
            endMuseVoice(!speech.source.legacy && speech.transcript.hasInterim ? .timeout : .ok)
        default: break
        }
    }

    private func replayMuseVoice(_ speech: MuseSpeech) {
        let samples = speech.recorded
        speech.recorded = []
        timeMuseVoice(speech, after: .milliseconds(60 * samples.count + 15000))
        speech.replay = Task { [weak self, key = speech.session, feed = speech.feed] in
            for (index, sample) in samples.enumerated() {
                if index > 0 { do { try await Task.sleep(for: .milliseconds(60)) } catch { return } }
                guard !Task.isCancelled else { return }
                guard feed.send(sample, at: .now) else {
                    await self?.finishMuseVoice(key, .invalid)
                    return
                }
            }
            await self?.replayedMuseVoice(key)
        }
    }

    private func replayedMuseVoice(_ key: AudioSession) {
        guard let speech = museVoice, speech.session == key else { return }
        speech.replay = nil
        timeMuseVoice(speech, after: .seconds(15))
        settleMuseVoice(speech, updated: false)
    }

    private func timeMuseVoice(_ speech: MuseSpeech, after interval: Duration) {
        speech.expiry?.cancel()
        let deadline = min(speech.deadline, .now.advanced(by: interval))
        speech.expiry = Task { [weak self, key = speech.session] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.finishMuseVoice(key, .timeout)
        }
    }

    private func settleMuseVoice(_ speech: MuseSpeech, updated: Bool) {
        speech.settle?.cancel()
        guard let delay = speech.transcript.settleDelay(legacy: speech.source.legacy, updated: updated) else {
            return
        }
        speech.settle = Task { [weak self, key = speech.session] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.finishMuseVoice(key, .ok)
        }
    }

    private func finishMuseVoice(_ key: AudioSession, _ status: MuseVoiceStatus) {
        guard !Task.isCancelled, museVoice?.session == key else { return }
        endMuseVoice(status)
    }

    func endMuseVoice(_ status: MuseVoiceStatus? = nil) {
        guard let speech = museVoice else { return }
        speech.stop()
        cancelVoice(.muse)
        audio?.end(speech.session)
        museVoice = nil
        state.muse.voice = .idle
        if let status {
            if speech.inputEnded {
                sendMuseRecognition(speech.source, status, text: speech.transcript.text)
            } else {
                rejectedMuseVoice = (speech.source, status)
            }
            switch status {
            case .network: state.muse.voiceIssue = "The voice connection was interrupted."
            case .service: state.muse.voiceIssue = "RayNeo couldn’t start voice recognition."
            case .timeout: state.muse.voiceIssue = "Voice recognition timed out."
            case .tooLong: state.muse.voiceIssue = "Try a shorter voice message."
            default: break
            }
        }
        endCompletion(.muse(speech.session.id))
        publish()
    }

    private func sendMuseRecognition(_ source: MuseSpeech.Source, _ status: MuseVoiceStatus, text: String = "") {
        if source.legacy {
            do {
                let response = try Message(type: 15, object: ["text": status == .ok ? text : "", "final": true])
                if response.encoded.count <= 65531 {
                    sendSpeech(13, on: source.link, response)
                } else {
                    sendSpeech(13, on: source.link, try Message(type: 15, object: ["text": "", "final": true]))
                }
            } catch { state.muse.voiceIssue = "Couldn’t send voice text to your glasses." }
        } else {
            for packet in status.packets(source.turn, text: text) {
                guard sendMuse(packet, on: source.link) != nil else { break }
            }
        }
    }
}

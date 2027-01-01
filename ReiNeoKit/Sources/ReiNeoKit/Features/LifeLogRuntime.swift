import Foundation

final class LifeLogSession {
    let link: Link
    let audio: AudioSession
    var display: Bool?
    var displayReceipt: UInt16?
    private var finalFeed: AudioFeed?
    private let timeout = SessionDeadline()
    private(set) var phase: LifeLogState.Phase = .connecting
    var started: Bool { phase == .transcribing || phase == .finishing }
    var task: String { audio.id.compact }

    init(link: Link, audio: AudioSession, runtime: GlassesRuntime) {
        self.link = link
        self.audio = audio
        watch(in: runtime, after: .seconds(20))
    }

    func beginTranscription() {
        timeout.cancel()
        phase = .transcribing
    }

    func finishInput(_ feed: AudioFeed, in runtime: GlassesRuntime) {
        finalFeed = feed
        feed.finishInput()
        phase = .finishing
        watch(in: runtime, after: .seconds(30))
    }

    private func watch(in runtime: GlassesRuntime, after delay: Duration) {
        timeout.arm(after: delay) { [weak runtime, audio] in
            await runtime?.lifeLogExpired(audio)
        }
    }

    func close() {
        timeout.cancel()
        finalFeed?.close()
        finalFeed = nil
    }

    deinit { finalFeed?.close() }
}

extension GlassesRuntime {
    public func showLifeLog(_ visible: Bool) {
        lifeLogVisible = visible
        updateLifeLogPage()
    }

    func updateLifeLogPage() {
        guard let lifeLog, lifeLog.started else { return }
        let visible = active && lifeLogVisible
        if lifeLog.display == visible {
            guard let receipt = lifeLog.displayReceipt, device?.awaitsAcknowledgment(receipt) != true else { return }
        }
        let receipt = sendSpeech(13, on: lifeLog.link, try LifeLogWire.viewing(visible))
        lifeLog.display = receipt == nil ? nil : visible
        lifeLog.displayReceipt = receipt
    }

    func receiveLifeLog(_ message: Message, on link: Link) throws {
        switch message.type {
        case 161:
            guard lifeLog == nil, let audio else { return }
            if let reason = state.lifeLogBlocker {
                declineLifeLog(on: link, reason: reason)
                return
            }
            guard !state.lifeLogSwitchedOff, let language = state.account.voice else {
                declineLifeLog(on: link, reason: "Turn on Life Log on your glasses.")
                return
            }
            do {
                let start = try audio.start(.lifeLog)
                let session = LifeLogSession(link: link, audio: start.session, runtime: self)
                lifeLog = session
                state.lifeLog.phase = session.phase
                state.lifeLog.text = ""
                state.lifeLog.issue = nil
                startVoice(.lifeLog(language: language, task: session.task), for: start.session)
            } catch {
                declineLifeLog(on: link, reason: "Another feature is using the glasses microphone.")
            }
        case 3, 163:
            guard let lifeLog, lifeLog.link == link, lifeLog.phase == .transcribing else { return }
            let audio = try LifeLogAudio(message)
            guard audio.task == nil || audio.task == lifeLog.task else { return }
            for frame in audio.frames {
                forwardAudio(frame.bytes, from: lifeLog.audio, activity: frame.activity)
            }
        case 164:
            // The device may also send cached packets from an earlier task.
            return
        case 165:
            let body = try message.object()
            guard body.integer("rc") != nil else { throw WireError.malformed }
            // A pending wake has not yet been assigned a task ID.
            if body["taskId"] == nil, wakes.contains(where: { $0.feature == .lifeLog && $0.link == link }) {
                cancelWake(.lifeLog)
            }
            guard let lifeLog, lifeLog.link == link, lifeLog.phase != .finishing,
                body["taskId"] == nil || body["taskId"] as? String == lifeLog.task
            else { return }
            guard lifeLog.started else {
                endLifeLog(notify: false)
                return
            }
            guard let audio, let feed = audio.feed(lifeLog.audio), audio.releaseInput(lifeLog.audio) else {
                failVoice(lifeLog.audio, "Life Log audio was interrupted.")
                return
            }
            beginCompletion(.lifeLog(lifeLog.audio.id))
            lifeLog.finishInput(feed, in: self)
            state.lifeLog.phase = lifeLog.phase
        default: break
        }
    }

    private func declineLifeLog(on link: Link, reason: String) {
        sendSpeech(13, on: link, try LifeLogWire.stop(started: false))
        lifeLogIssue(reason)
    }

    fileprivate func lifeLogExpired(_ id: AudioSession) {
        guard !Task.isCancelled, lifeLog?.audio == id else { return }
        endLifeLog(notify: true)
        lifeLogIssue("Life Log timed out. Only confirmed text has been saved.")
    }

    func lifeLogEvent(_ event: VoiceEvent, _ key: AudioSession) {
        guard let lifeLog, key == lifeLog.audio else { return }
        switch event {
        case .ready:
            guard lifeLog.phase == .connecting else { return }
            if let reason = state.lifeLogBlocker {
                endLifeLog(notify: true)
                lifeLogIssue(reason)
                return
            }
            guard sendSpeech(13, on: lifeLog.link, try LifeLogWire.start(lifeLog.task)) != nil else {
                endLifeLog(notify: false)
                lifeLogIssue("Couldn’t start Life Log on your glasses.")
                return
            }
            lifeLog.beginTranscription()
            state.lifeLog.phase = lifeLog.phase
            updateLifeLogPage()
            log("Life Log transcription started")
            publish()
        case .dictation(let round, let text, let final):
            guard lifeLog.started, !round.isEmpty, !text.isEmpty else { return }
            guard text.utf8.count <= 32_768 else {
                failVoice(key, "The Life Log transcript was too long.")
                return
            }
            if state.lifeLog.text != text {
                state.lifeLog.text = text
                publish()
            }
            if final {
                let now = Date()
                archive(.lifeLog) { try await $0.saveDictation(text, session: key.id, round: round, at: now) }
            }
        case .finished: endLifeLog(notify: true, waitForHistory: true)
        default: return
        }
    }

    public func stopLifeLog() {
        cancelWake(.lifeLog)
        endLifeLog(notify: true)
    }

    func endLifeLog(notify: Bool, waitForHistory: Bool = false) {
        guard let session = lifeLog else { return }
        lifeLog = nil
        session.close()
        let job = SpeechCompletion.lifeLog(session.audio.id)
        if waitForHistory, session.phase == .finishing, let saving = historyWrite {
            historyWrite = Task { [weak self] in
                await saving.value
                await self?.endCompletion(job)
            }
        } else {
            endCompletion(job)
        }
        cancelVoice(.lifeLog)
        audio?.end(session.audio)
        if notify && session.phase != .finishing {
            sendSpeech(13, on: session.link, try LifeLogWire.stop(started: session.started))
        }
        state.lifeLog.phase = .idle
        state.lifeLog.text = ""
        log("Life Log transcription ended")
        publish()
    }
}

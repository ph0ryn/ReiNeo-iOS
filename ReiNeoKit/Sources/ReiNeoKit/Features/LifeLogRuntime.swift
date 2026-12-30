import Foundation

final class LifeLogSession {
    let link: Link
    let audio: AudioSession
    var finalFeed: AudioFeed?
    var timeout: Task<Void, Never>?
    var started = false
    var task: String { audio.id.compact }

    init(link: Link, audio: AudioSession) {
        self.link = link
        self.audio = audio
    }
}

extension GlassesRuntime {
    public func showLifeLog(_ visible: Bool) {
        lifeLogVisible = visible
        updateLifeLogPage()
    }

    func updateLifeLogPage() {
        guard let lifeLog, lifeLog.started else { return }
        sendSpeech(13, on: lifeLog.link, try LifeLogWire.viewing(active && lifeLogVisible))
    }

    func receiveLifeLog(_ message: Message, on link: Link) throws {
        switch message.type {
        case 161:
            guard lifeLog == nil, let audio else { return }
            if let reason = lifeLogBlocker {
                declineLifeLog(on: link, reason: reason)
                return
            }
            guard state.info.lifeLog != false, state.lifeLog.pending != false, let language = state.account.voice
            else {
                declineLifeLog(on: link, reason: "Turn on Life Log on your glasses.")
                return
            }
            do {
                let start = try audio.start(.lifeLog)
                let session = LifeLogSession(link: link, audio: start.session)
                lifeLog = session
                state.lifeLog.phase = .connecting
                state.lifeLog.text = ""
                state.lifeLog.issue = nil
                startVoice(.lifeLog(language: language, task: session.task), for: start.session)
                expireLifeLog(session, after: .seconds(20))
            } catch {
                declineLifeLog(on: link, reason: "Another feature is using the glasses microphone.")
            }
        case 3, 163:
            guard let lifeLog, lifeLog.link == link, state.lifeLog.phase == .transcribing else { return }
            let audio = try LifeLogAudio(message)
            guard audio.task == nil || audio.task == lifeLog.task else { return }
            for frame in audio.frames {
                forwardAudio(frame.bytes, from: lifeLog.audio, activity: frame.activity)
            }
        case 164:
            // The device may also send cached packets from an earlier task.
            return
        case 165:
            guard let lifeLog, lifeLog.link == link, state.lifeLog.phase != .finishing else { return }
            let body = try message.object()
            guard body["rc"] is Int, body["taskId"] == nil || body["taskId"] as? String == lifeLog.task else {
                return
            }
            guard lifeLog.started else {
                endLifeLog(notify: false)
                return
            }
            guard let audio, let feed = audio.feed(lifeLog.audio), audio.releaseInput(lifeLog.audio) else {
                failVoice(lifeLog.audio, "Life Log audio was interrupted.")
                return
            }
            lifeLog.finalFeed = feed
            beginCompletion(.lifeLog(lifeLog.audio.id))
            feed.finishInput()
            state.lifeLog.phase = .finishing
            expireLifeLog(lifeLog, after: .seconds(30))
        default: break
        }
    }

    private func declineLifeLog(on link: Link, reason: String) {
        sendSpeech(13, on: link, try LifeLogWire.stop(started: false))
        lifeLogIssue(reason)
    }

    private func expireLifeLog(_ session: LifeLogSession, after duration: Duration) {
        let id = session.audio
        session.timeout?.cancel()
        session.timeout = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            await self?.lifeLogExpired(id)
        }
    }

    private func lifeLogExpired(_ id: AudioSession) {
        guard !Task.isCancelled, lifeLog?.audio == id else { return }
        endLifeLog(notify: true)
        lifeLogIssue("Life Log timed out. Only confirmed text has been saved.")
    }

    func lifeLogEvent(_ event: VoiceEvent, _ key: AudioSession) {
        guard let lifeLog, key == lifeLog.audio else { return }
        switch event {
        case .ready:
            guard !lifeLog.started, state.lifeLog.phase == .connecting else { return }
            if let reason = lifeLogBlocker {
                endLifeLog(notify: true)
                lifeLogIssue(reason)
                return
            }
            lifeLog.timeout?.cancel()
            lifeLog.started = true
            state.lifeLog.phase = .transcribing
            sendSpeech(13, on: lifeLog.link, try LifeLogWire.start(lifeLog.task))
            updateLifeLogPage()
            log("Life Log transcription started")
        case .dictation(let round, let text, let final):
            guard lifeLog.started, !round.isEmpty, !text.isEmpty else { return }
            guard text.utf8.count <= 32_768 else {
                failVoice(key, "The Life Log transcript was too long.")
                return
            }
            state.lifeLog.text = text
            if final {
                let now = Date()
                archive { try await $0.saveDictation(text, session: key.id, round: round, at: now) }
            }
        case .finished: endLifeLog(notify: true, waitForHistory: true)
        default: return
        }
    }

    public func stopLifeLog() { endLifeLog(notify: true) }

    func endLifeLog(notify: Bool, waitForHistory: Bool = false) {
        guard let session = lifeLog else { return }
        lifeLog = nil
        session.timeout?.cancel()
        session.finalFeed?.close()
        let job = SpeechCompletion.lifeLog(session.audio.id)
        if waitForHistory, session.finalFeed != nil, let saving = historyWrite {
            historyWrite = Task { [weak self] in
                await saving.value
                await self?.endCompletion(job)
            }
        } else {
            endCompletion(job)
        }
        cancelVoice(.lifeLog)
        audio?.end(session.audio)
        if notify && state.lifeLog.phase != .finishing {
            sendSpeech(13, on: session.link, try LifeLogWire.stop(started: session.started))
        }
        state.lifeLog.phase = .idle
        state.lifeLog.text = ""
        log("Life Log transcription ended")
        publish()
    }
}

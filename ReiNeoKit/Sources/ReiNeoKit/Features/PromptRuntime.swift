import Foundation

public struct PromptState: Equatable, Sendable {
    public enum Phase: Sendable, Equatable {
        case idle, checking, opening, transferring, starting, playing, pausing, paused, resuming, stopping
    }
    public internal(set) var phase: Phase = .idle
    public internal(set) var script: PromptScript?
    public internal(set) var mode: PromptMode?
    public internal(set) var position = PromptPosition.start
    public internal(set) var progress = 0.0
    public internal(set) var listening = false
    public internal(set) var issue: String?
    var transferID: String?
}

final class PromptSession {
    let id = UUID()
    let link: Link
    let script: PromptScript
    let mode: PromptMode
    var upload: FileUpload
    var reader: PromptReader
    var fileAccepted = false
    var cueSent = false
    var owner: AudioSession?
    let timeout = SessionDeadline()
    var expires = ContinuousClock.now
    var readBack: Task<Void, Never>?

    func stopWatching() {
        timeout.cancel()
        readBack?.cancel()
        readBack = nil
    }

    init(_ script: PromptScript, mode: PromptMode, link: Link, reader: PromptReader, file: FileSender) {
        self.script = script
        self.mode = mode
        self.link = link
        self.reader = reader
        self.upload = FileUpload(file)
    }
}

extension GlassesRuntime {
    public func presentScript(_ script: PromptScript, mode: PromptMode) async {
        guard prompter == nil, let connection = device?.id, state.connection.ready else { return }
        guard script.valid else {
            finishPrompt(ScriptError.invalid.localizedDescription)
            return
        }
        if mode == .followSpeech, let reason = promptVoiceBlocker {
            finishPrompt(reason)
            return
        }
        let reader = await Task.detached(priority: .userInitiated) { PromptReader(script.text, mode: mode) }.value
        guard !Task.isCancelled, prompter == nil, device?.id == connection, state.connection.ready else { return }
        do {
            let link: Link = state.mfiVerified ? .mfi : .ble
            let session = try PromptSession(script, mode: mode, link: link, reader: reader, file: script.file())
            prompter = session
            state.prompt = PromptState(phase: .checking, script: script, mode: mode)
            guard send(20, try PromptWire.query().encoded, on: link) != nil else {
                return finishPrompt("Couldn’t check the teleprompter.")
            }
            watchPrompt(session, seconds: 8)
            publish()
        } catch { finishPrompt("Couldn’t prepare this script for the glasses.") }
    }

    private var promptVoiceBlocker: String? {
        if let reason = state.scriptVoiceRequirement { return reason }
        guard let audio, audio.owner == nil else {
            return "Another feature is using the microphone."
        }
        return nil
    }

    func receivePrompt(_ message: Message, on link: Link) throws {
        guard let session = prompter else { return }
        if message.type == 9 {
            guard let owner = session.owner, state.prompt.phase == .playing else { return }
            for chunk in try PromptWire.audio(message.data) { forwardAudio(chunk, from: owner) }
            return
        }
        if message.type == 10 {
            guard try message.object()["action"] as? Int == 2 else { return }
            try reconcilePrompt(PromptReport(message), session: session)
            return
        }
        guard [2, 3, 4, 5, 6, 7, 8, 11].contains(message.type) else { return }
        let values = try message.object()
        if let code = values.integer("code") { log("Teleprompter event \(message.type), result \(code)") }
        guard values["did"] as? String == session.script.id.compact else { return }
        if message.type == 2 {
            receivePromptStart(values, session: session)
        } else if message.type == 8, let page = values.integer("pageOffset"),
            let highlight = values.integer("highLightOffset"),
            state.prompt.phase == .playing || state.prompt.phase == .paused,
            (0...session.reader.length).contains(page), (0...session.reader.length).contains(highlight)
        {
            // A manual move can echo the requested offsets even when the displayed page stays put.
            if session.mode == .manual, values.integer("action") == 2 {
                send(20, try PromptWire.query().encoded, on: link)
                return
            }
            let position = PromptPosition(page: page, highlight: highlight)
            if state.prompt.position != position {
                state.prompt.position = position
                session.reader.seek(highlight)
            }
        } else if [3, 4, 5, 6].contains(message.type) {
            if message.type == 3, values.integer("action") == 2, state.prompt.phase == .starting,
                session.cueSent, let code = values.integer("code"), code != 1
            {
                declineScript(code)
                return
            }
            // Read back the actual state instead of treating an ACK as a display change.
            send(20, try PromptWire.query().encoded, on: link)
        }
    }

    private func declineScript(_ code: Int) {
        finishPrompt(
            code == 18
                ? "Open both temples on your glasses, then try again."
                : "The glasses declined the script (code \(code)).")
    }

    private func receivePromptStart(_ values: [String: Any], session: PromptSession) {
        guard values.integer("action") == 2, let code = values.integer("code") else { return }
        switch (state.prompt.phase, code) {
        case (.opening, 1):
            let offer = session.upload.sender.info
            guard (values["checksum"] as? String)?.lowercased() == offer.md5 else {
                finishPrompt("The glasses reported a different script.")
                return
            }
            state.prompt.transferID = offer.id
            state.prompt.phase = .transferring
            guard sendTransfer(.offer(offer), on: session.link) else {
                finishPrompt("Couldn’t send the script offer.")
                return
            }
            watchPrompt(session, seconds: 120)
        case (.transferring, 7):
            guard let total = values.integer("total"), total == session.upload.sender.info.size else {
                finishPrompt("The glasses reported a different script length.")
                return
            }
            session.fileAccepted = true
            awaitPreviewIfReady(session)
        case (.transferring, 1), (.opening, 7): break
        case (.opening, _), (.transferring, _): declineScript(code)
        default: break
        }
    }

    // The file service and teleprompter acknowledge independently. A cue sent before preview is lost.
    private func awaitPreviewIfReady(_ session: PromptSession) {
        guard session.upload.finished, session.fileAccepted else { return }
        state.prompt.phase = .starting
        watchPrompt(session, seconds: 10, readBack: true)
    }

    private func reconcilePrompt(_ report: PromptReport, session: PromptSession) throws {
        let phase = state.prompt.phase
        log("Teleprompter state \(report.state.rawValue)")
        if phase == .checking {
            guard report.state == .idle, report.document.isEmpty, report.checksum.isEmpty else {
                finishPrompt("Close the current script on your glasses first.")
                return
            }
            let start = try PromptWire.start(session.upload.sender.info, mode: session.mode, layout: report.layout)
            guard send(20, start.encoded, on: session.link) != nil else {
                return finishPrompt("Couldn’t send the script to your glasses.")
            }
            state.prompt.phase = .opening
            watchPrompt(session, seconds: 10)
            return
        }
        guard phase != .opening, phase != .transferring else { return }
        if report.state == .idle {
            if phase != .starting { finishPrompt() }
            return
        }
        guard report.document == session.script.id.compact,
            report.checksum.lowercased() == session.upload.sender.info.md5
        else {
            finishPrompt("The glasses reported a different script.")
            return
        }
        guard report.position.page <= session.reader.length, report.position.highlight <= session.reader.length
        else { throw WireError.malformed }
        if phase == .stopping { return }
        state.prompt.position = report.position
        session.reader.seek(report.position.highlight)
        switch report.state {
        case .previewing where phase == .starting && !session.cueSent:
            let cue = try PromptWire.cue(session.upload.sender.info, mode: session.mode, layout: report.layout)
            guard send(20, cue.encoded, on: session.link) != nil else {
                return finishPrompt("Couldn’t start the teleprompter.")
            }
            session.cueSent = true
            watchPrompt(session, seconds: 10, readBack: true)
        case .playing where phase != .pausing:
            session.stopWatching()
            state.prompt.phase = .playing
            if session.mode == .followSpeech && session.owner == nil {
                guard report.mode == .followSpeech else {
                    stopScript()
                    state.prompt.issue = "The glasses didn’t enable speech tracking."
                    return
                }
                if let reason = promptVoiceBlocker {
                    stopScript()
                    state.prompt.issue = reason
                    return
                }
                guard let owner = try audio?.start(.teleprompter).session, let language = state.account.voice else {
                    return
                }
                session.owner = owner
                startVoice(.recognition(language), for: owner)
            }
        case .paused where phase != .resuming:
            session.stopWatching()
            releasePromptAudio(session)
            state.prompt.phase = .paused
        default: break
        }
    }

    func receiveScriptTransfer(_ packet: Transfer, on link: Link) {
        guard let session = prompter,
            state.prompt.phase == .transferring, !session.upload.finished, packet.id == session.upload.sender.info.id
        else { return }
        do {
            if let response = try session.upload.accept(packet) {
                guard sendTransfer(response, on: link) else {
                    finishPrompt("Couldn’t send the script data.")
                    return
                }
                let progress = Double(session.upload.sent) / Double(session.upload.sender.info.size)
                if progress > state.prompt.progress {
                    state.prompt.progress = progress
                    watchPrompt(session, seconds: 120)
                }
            }
            if session.upload.finished {
                log("Glasses confirmed script transfer")
                state.prompt.transferID = nil
                watchPrompt(session, seconds: 10)
                awaitPreviewIfReady(session)
            }
        } catch {
            finishPrompt("The glasses didn’t confirm the complete script transfer.")
        }
    }

    public func moveScript(forward: Bool) {
        guard let session = prompter, state.prompt.phase == .playing || state.prompt.phase == .paused else { return }
        setReadingPosition(session) { $0.move(from: state.prompt.position, forward: forward) }
    }

    private func setReadingPosition(_ session: PromptSession, move: (inout PromptReader) -> PromptPosition?) {
        var reader = session.reader
        guard let position = move(&reader) else { return }
        defer { publish() }
        guard let request = try? PromptWire.command(8, document: session.script.id, position: position),
            send(20, request.encoded, on: session.link) != nil
        else {
            state.prompt.issue = "Couldn’t send the new reading position."
            return
        }
        session.reader = reader
        state.prompt.position = position
        state.prompt.issue = nil
    }

    func promptVoice(_ event: VoiceEvent, _ key: AudioSession) {
        guard let session = prompter, key == session.owner else { return }
        switch event {
        case .ready:
            state.prompt.listening = true
            publish()
        case .transcript(let text, _):
            setReadingPosition(session) { $0.hear(text) }
        case .finished:
            stopScript()
            state.prompt.issue = "Speech recognition ended."
            publish()
        default: break
        }
    }

    public func pauseScript() {
        guard let session = prompter, state.prompt.phase == .playing else { return }
        releasePromptAudio(session)
        controlScript(4, session, .pausing)
    }

    public func resumeScript() {
        guard let session = prompter, state.prompt.phase == .paused else { return }
        if session.mode == .followSpeech, let issue = promptVoiceBlocker {
            state.prompt.issue = issue
            publish()
            return
        }
        controlScript(5, session, .resuming)
    }

    public func stopScript() {
        guard let session = prompter else { return }
        switch state.prompt.phase {
        case .checking: finishPrompt()
        case .transferring:
            guard sendTransfer(.cancel(session.upload.sender.info.id, "cancelled"), on: session.link) else {
                finishPrompt("Couldn’t cancel the script transfer.")
                return
            }
            finishPrompt()
        case .idle, .stopping: return
        default:
            releasePromptAudio(session)
            controlScript(6, session, .stopping)
        }
    }

    private func controlScript(_ type: UInt32, _ session: PromptSession, _ transition: PromptState.Phase) {
        do {
            let message = try PromptWire.command(type, document: session.script.id, position: state.prompt.position)
            state.prompt.phase = transition
            send(20, message.encoded, on: session.link)
            watchPrompt(session, seconds: 8, readBack: true)
            publish()
        } catch { finishPrompt("Couldn’t control the teleprompter.") }
    }

    private func watchPrompt(_ session: PromptSession, seconds: Int, readBack: Bool = false) {
        session.expires = .now.advanced(by: .seconds(seconds))
        schedulePromptCheck(session)
        guard readBack else { return }
        session.readBack?.cancel()
        session.readBack = Task { [weak self, id = session.id] in
            for delay in [500, 1500, 3000] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                await self?.checkPrompt(id)
            }
        }
    }

    private func schedulePromptCheck(_ session: PromptSession) {
        session.timeout.scheduleCheck(at: session.expires) { [weak self, id = session.id] in
            await self?.promptExpired(id)
        }
    }

    private func checkPrompt(_ id: UUID) {
        guard !Task.isCancelled, let session = prompter, session.id == id else { return }
        do { send(20, try PromptWire.query().encoded, on: session.link) } catch {
            finishPrompt("Couldn’t check the teleprompter.")
        }
    }

    private func promptExpired(_ id: UUID) {
        guard !Task.isCancelled, let session = prompter, session.id == id else { return }
        session.timeout.cancel()
        guard ContinuousClock.now >= session.expires else {
            schedulePromptCheck(session)
            return
        }
        finishPrompt("The glasses didn’t confirm the teleprompter state. Check the display before trying again.")
    }

    func disconnectPrompt() {
        if prompter != nil {
            finishPrompt("Disconnected from the teleprompter. Check the glasses before starting again.")
        }
    }

    private func releasePromptAudio(_ session: PromptSession) {
        guard let owner = session.owner else { return }
        releaseAudioSource(owner)
        cancelVoice(.teleprompter)
        session.owner = nil
        state.prompt.listening = false
    }

    private func finishPrompt(_ issue: String? = nil) {
        if let session = prompter {
            session.stopWatching()
            releasePromptAudio(session)
        }
        prompter = nil
        state.prompt = PromptState(issue: issue)
        publish()
    }
}

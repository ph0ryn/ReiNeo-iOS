import Foundation

public struct RecordingState: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle, preparing, starting, recording, pausing, paused, resuming, stopping
    }
    public enum InventoryRead: Sendable, Equatable {
        case idle, checking, received(RecordingInventory), failed(String)
    }
    public internal(set) var phase: Phase = .idle
    public internal(set) var allowFromGlasses = false
    public internal(set) var seconds = 0
    public internal(set) var markers = 0
    public internal(set) var inventoryRead: InventoryRead = .idle
    public var inventory: RecordingInventory? {
        if case .received(let result) = inventoryRead { return result }
        return nil
    }
    public internal(set) var pendingSaves = 0
    public internal(set) var revision = 0
    public internal(set) var issue: String?
}

final class RecordingSession {
    let request: RecordingStart
    let audio: AudioSession
    let link: Link
    let fromGlasses: Bool
    var sink: RecordingSink?
    var display: RecordingPage?
    var meter: RecordingMeter?
    private var timeout: Task<Void, Never>?
    var lastProgress = ContinuousClock.now
    var deadline: ContinuousClock.Instant { lastProgress.advanced(by: .seconds(10)) }
    var samples = 0

    init(request: RecordingStart, audio: AudioSession, link: Link, fromGlasses: Bool) {
        self.request = request
        self.audio = audio
        self.link = link
        self.fromGlasses = fromGlasses
    }

    func enter(_ phase: RecordingState.Phase, in runtime: GlassesRuntime) {
        cancelTimeout()
        guard phase != .paused else { return }
        lastProgress = .now
        scheduleCheck(phase, in: runtime)
    }

    func scheduleCheck(_ phase: RecordingState.Phase, in runtime: GlassesRuntime) {
        timeout = Task { [weak runtime, deadline, audio] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await runtime?.checkRecordingProgress(audio, phase, at: .now)
        }
    }

    func cancelTimeout() {
        timeout?.cancel()
        timeout = nil
    }

    func finish(complete: Bool) {
        cancelTimeout()
        sink?.finish(complete: complete)
    }

    deinit { timeout?.cancel() }
}

extension GlassesRuntime {
    private static let recordingKey = "recording.allowFromGlasses"

    func restoreRecordingPreferences() {
        state.recording.allowFromGlasses =
            registeredPeer != nil
            && defaults.string(forKey: Self.recordingKey) == registeredPeer?.uuidString
    }

    public func allowRecordingFromGlasses(_ enabled: Bool) {
        if enabled {
            guard let peer = registeredPeer, peer == device?.peer.id, state.connection.ready else {
                recordingIssue("Connect your glasses to allow recording starts.")
                return
            }
            defaults.set(peer.uuidString, forKey: Self.recordingKey)
        } else {
            defaults.removeObject(forKey: Self.recordingKey)
        }
        state.recording.allowFromGlasses = enabled
        state.recording.issue = nil
        if !enabled {
            cancelWake(.recording)
            if recording?.fromGlasses == true { stopRecording() }
        }
        publish()
    }

    public func checkRecordings() {
        guard state.connection.ready, inventoryCheck == nil else { return }
        // An earlier empty list cannot identify unmarked audio on a new recording.
        state.recording.inventoryRead = .checking
        guard sendSpeech(14, on: .ble, try RecordingWire.inventory()) != nil else {
            finishInventoryCheck(.failed("Couldn’t request the recording list."))
            publish()
            return
        }
        inventoryCheck = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            await self?.inventoryExpired()
        }
        publish()
    }

    func inventoryExpired() {
        guard !Task.isCancelled, inventoryCheck != nil else { return }
        finishInventoryCheck(.failed("Your glasses didn’t return the recording list."))
        publish()
    }

    func finishInventoryCheck(_ result: RecordingState.InventoryRead) {
        inventoryCheck?.cancel()
        inventoryCheck = nil
        state.recording.inventoryRead = result
    }

    public func deleteRecording(_ id: UUID) async throws {
        try await recordings.delete(id)
        state.recording.revision += 1
        publish()
    }

    public func startRecording() {
        guard state.connection.ready, recording == nil else { return }
        beginRecording(RecordingStart(), on: state.mfiVerified ? .mfi : .ble, fromGlasses: false)
    }

    private func beginRecording(_ request: RecordingStart, on link: Link, fromGlasses: Bool) {
        guard let audio else { return }
        func decline(_ code: Int, _ reason: String) {
            if fromGlasses { sendSpeech(14, on: link, try request.message(result: code)) }
            recordingIssue(reason)
        }
        guard !fromGlasses || state.recording.allowFromGlasses else {
            decline(20, "Allow starts from your glasses in Recordings.")
            return
        }
        guard state.info.microphone == true else {
            decline(21, "Allow microphone access on your glasses.")
            return
        }
        guard recording == nil else {
            decline(20, "A recording is already in progress.")
            return
        }
        let session: RecordingSession
        do {
            let allocation = try audio.start(.recording)
            guard !allocation.duplicate else { return }
            // Write to the local spool directly. Only an active assistant needs a live feed.
            audio.stopListening(allocation.session)
            audio.pause(allocation.session)
            session = RecordingSession(
                request: request, audio: allocation.session, link: link, fromGlasses: fromGlasses)
        } catch {
            decline(20, "Another feature is using the glasses microphone.")
            return
        }
        recording = session
        state.recording.issue = nil
        state.recording.seconds = 0
        state.recording.markers = 0
        checkRecordings()
        setRecordingPhase(.preparing)
        let key = session.audio
        Task { await prepareRecording(key) }
    }

    private func prepareRecording(_ key: AudioSession) async {
        guard let session = recording, session.audio == key else { return }
        let request = session.request
        let link = session.link
        let fromGlasses = session.fromGlasses
        do {
            let sink = try await recordings.begin(kind: .recording)
            guard let current = recording, current.audio == key else {
                sink.finish(complete: false)
                _ = try await sink.result.value
                return
            }
            current.sink = sink
            state.recording.pendingSaves += 1
            if fromGlasses {
                sendSpeech(14, on: link, try request.message(result: 1))
                setRecordingPhase(.recording)
            } else {
                sendSpeech(14, on: link, try request.message())
                setRecordingPhase(.starting)
            }
            let result = await sink.result.result
            state.recording.pendingSaves -= 1
            if try result.get() != nil { state.recording.revision += 1 }
            publish()
        } catch {
            if recording?.audio == key {
                if state.recording.phase == .preparing {
                    if fromGlasses { sendSpeech(14, on: link, try request.message(result: 3)) }
                } else {
                    sendSpeech(14, on: link, try RecordingWire.Control.stop.message(request.id, code: 3))
                }
                finishRecording(complete: false)
            }
            recordingIssue((error as? RecordingError ?? .unavailable).localizedDescription)
        }
    }

    private func setRecordingPhase(_ phase: RecordingState.Phase) {
        guard let recording else { return }
        recording.enter(phase, in: self)
        state.recording.phase = phase
        if phase == .recording {
            audio?.resume(recording.audio)
        } else {
            if audio?.current(.assistant) != nil, audio?.owner == recording.audio { endAssistant(reason: 1) }
            audio?.pause(recording.audio)
        }
        updateRecordingDisplay()
        log("Recording \(phase)")
        publish()
    }

    func checkRecordingProgress(_ id: AudioSession, _ phase: RecordingState.Phase, at now: ContinuousClock.Instant) {
        guard !Task.isCancelled, let recording, recording.audio == id, state.recording.phase == phase else {
            return
        }
        // Recheck relative to the last packet, without starting a new timer per packet.
        if now < recording.deadline {
            recording.scheduleCheck(phase, in: self)
            return
        }
        recordingTimedOut(recording, phase)
    }

    // A packet or a stop can reach the actor before a delayed timer after suspension.
    private func interruptIfStalled(_ session: RecordingSession, notify: Bool = true) -> Bool {
        guard state.recording.phase == .recording, ContinuousClock.now >= session.deadline else { return false }
        recordingTimedOut(session, .recording, notify: notify)
        return true
    }

    private func recordingTimedOut(_ recording: RecordingSession, _ phase: RecordingState.Phase, notify: Bool = true) {
        if phase == .preparing, recording.fromGlasses {
            sendSpeech(14, on: recording.link, try recording.request.message(result: 27))
        } else if notify, phase != .stopping && phase != .preparing {
            sendSpeech(14, on: recording.link, try RecordingWire.Control.stop.message(recording.request.id))
        }
        finishRecording(complete: false)
        recordingIssue(
            phase == .recording
                ? "No audio arrived for 10 seconds. Check the recorder on your glasses."
                : "No recording confirmation. Check the recorder on your glasses.")
    }

    public func pauseRecording() {
        guard let recording, state.recording.phase == .recording, !interruptIfStalled(recording) else { return }
        setRecordingPhase(.pausing)
        sendSpeech(14, on: recording.link, try RecordingWire.Control.pause.message(recording.request.id))
    }

    public func resumeRecording() {
        guard let recording, state.recording.phase == .paused, state.info.microphone == true else { return }
        setRecordingPhase(.resuming)
        sendSpeech(14, on: recording.link, try RecordingWire.Control.resume.message(recording.request.id))
    }

    public func markRecording() {
        guard let recording, state.recording.phase == .recording, !interruptIfStalled(recording) else { return }
        do {
            try recording.sink?.mark()
            state.recording.markers += 1
            publish()
        } catch { storageBacklog() }
    }

    public func stopRecording() {
        guard let recording, state.recording.phase != .stopping, !interruptIfStalled(recording) else { return }
        if state.recording.phase == .preparing {
            if recording.fromGlasses {
                sendSpeech(14, on: recording.link, try recording.request.message(result: 20))
            }
            finishRecording(complete: false)
            return
        }
        setRecordingPhase(.stopping)
        sendSpeech(14, on: recording.link, try RecordingWire.Control.stop.message(recording.request.id))
    }

    private func recordingIssue(_ issue: String) {
        state.recording.issue = issue
        log(issue)
        publish()
    }

    func interruptRecording() {
        guard recording != nil else { return }
        finishRecording(complete: false)
        recordingIssue("Recording was interrupted. Check your glasses for any remaining audio.")
    }

    private func storageBacklog() {
        stopRecording()
        finishRecording(complete: false)
        recordingIssue(RecordingError.backlog.localizedDescription)
    }

    private func finishRecording(complete: Bool) {
        guard let recording else { return }
        stopRecordingMeter()
        self.recording = nil
        recording.finish(complete: complete)
        if audio?.owner == recording.audio, audio?.current(.assistant) != nil { endAssistant(reason: 1) }
        audio?.end(recording.audio)
        state.recording.phase = .idle
        if complete, recording.samples == 0 {
            recordingIssue("No audio arrived. Check for an offline copy on your glasses.")
        }
        log(complete ? "Recording finished" : "Recording interrupted")
        publish()
    }

    func receiveRecording(_ message: Message, on link: Link) throws {
        switch message.type {
        case 1:
            let request = try RecordingStart(message)
            if let result = request.result {
                guard let recording, recording.link == link, request.id == recording.request.id,
                    request.sid == nil || request.sid == recording.request.sid,
                    state.recording.phase == .starting
                else { return }
                if result == 1 {
                    setRecordingPhase(.recording)
                } else {
                    finishRecording(complete: false)
                    recordingIssue(RecordingWire.startError(result))
                }
            } else if let recording, request.id == recording.request.id, recording.fromGlasses {
                if recording.sink != nil, recording.link == link, state.recording.phase != .stopping {
                    sendSpeech(14, on: link, try recording.request.message(result: 1))
                }
            } else {
                beginRecording(request, on: link, fromGlasses: true)
            }
        case 3:
            guard let recording, recording.link == link, state.recording.phase == .recording,
                let sink = recording.sink
            else { return }
            let data = try RecordingData(message)
            guard data.id == nil || data.id == recording.request.id,
                data.sid == nil || data.sid == recording.request.sid,
                data.isLive(pending: state.recording.inventory?.pending ?? true),
                !interruptIfStalled(recording)
            else { return }
            let batch: OpusBatch
            do { batch = try OpusBatch(message.data) } catch {
                stopRecording()
                finishRecording(complete: false)
                recordingIssue("An audio packet was damaged. Check your glasses for a copy.")
                throw error
            }
            do { try sink.append(batch) } catch {
                storageBacklog()
                return
            }
            recording.samples += batch.samples
            recording.lastProgress = .now
            state.recording.seconds = recording.samples / OpusBatch.rate
            if audio?.current(.assistant) != nil {
                for packet in batch.individualPackets { forwardAudio(packet, from: recording.audio) }
            }
            recording.meter?.append(batch)
        case 12:
            do {
                finishInventoryCheck(.received(try RecordingInventory(message)))
            } catch {
                finishInventoryCheck(.failed("Couldn’t read the recording list from your glasses."))
                throw error
            }
        case 5, 7:
            checkRecordings()
        case 6:
            guard let recording, recording.link == link, state.recording.phase == .stopping,
                try message.object()["uuid"] as? String == recording.request.id
            else { return }
            finishRecording(complete: true)
        default:
            try receiveRecordingControl(message, on: link)
        }
    }

    private func receiveRecordingControl(_ message: Message, on link: Link) throws {
        guard let recording, recording.link == link,
            let command = RecordingWire.Control(rawValue: message.type)
        else { return }
        let body = try message.object()
        let id = recording.request.id
        guard body["uuid"] as? String == id, let action = body.integer("action"), action == 1 || action == 2 else {
            return
        }
        let phase = state.recording.phase
        let code = body.integer("code")
        switch command {
        case .stop:
            guard action == 1 || phase == .stopping else { return }
            guard let code else { throw WireError.malformed }
            if !interruptIfStalled(recording, notify: false) {
                let issue = RecordingWire.stopError(code)
                finishRecording(complete: issue == nil)
                if let issue { recordingIssue(issue) }
            }
        case .pause:
            guard phase == .pausing || (action == 1 && phase == .recording), !interruptIfStalled(recording)
            else { return }
            setRecordingPhase(.paused)
        case .resume:
            guard phase == .resuming || (action == 1 && phase == .paused), state.info.microphone == true else {
                return
            }
            setRecordingPhase(.recording)
        case .mark:
            guard action == 1, phase == .recording else { return }
            markRecording()
        }
        if action == 1 {
            sendSpeech(14, on: link, try command.message(id, response: true, code: command == .stop ? code : 1))
        }
    }
}

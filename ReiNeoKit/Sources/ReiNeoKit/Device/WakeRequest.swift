import Foundation

/// iOS can restore a subscribed link before the account and the first device reports.
struct WakeRequest {
    let feature: AudioFeature
    private(set) var captionsOnly = false
    let id: String?
    // A lost MFi path leaves only a match for a BLE retry until the original deadline.
    var link: Link?
    let frame: Frame
    let message: Message
    let deadline: ContinuousClock.Instant

    init?(_ frame: Frame, _ message: Message, link: Link) throws {
        switch (frame.bus, message.type) {
        case (19, 1):
            guard case .start(let sid, let only) = try CaptionEvent(message) else { return nil }
            captionsOnly = only
            feature = .captions
            id = sid
        case (23, 1):
            guard case .start(let sid, _) = try AnswerEvent(message) else { return nil }
            feature = .answers
            id = sid
        case (13, 1):
            guard case .wake = try AssistantEvent(message) else { return nil }
            feature = .assistant
            id = nil
        case (13, 161):
            feature = .lifeLog
            id = nil
        case (14, 1):
            let start = try RecordingStart(message)
            guard start.result == nil else { return nil }
            feature = .recording
            id = start.id
        default: return nil
        }
        guard message.data.isEmpty, message.text.utf8.count <= 16384 else { throw WireError.malformed }
        self.frame = frame
        self.message = message
        self.link = link
        self.deadline = .now.advanced(by: .seconds(5))
    }
}

extension GlassesRuntime {
    @discardableResult
    func retryWakeOnBLE(_ frame: Frame) -> Bool {
        // The transport number and ACK flag may change when the glasses switch links.
        guard
            let index = wakes.firstIndex(where: {
                $0.link != .ble && $0.frame.bus == frame.bus && $0.frame.payload == frame.payload
            })
        else { return false }
        wakes[index].link = .ble
        drainWakes()
        return true
    }

    func holdWake(_ frame: Frame, _ message: Message, on link: Link) throws -> Bool {
        if !wakes.isEmpty {
            switch (frame.bus, message.type) {
            case (13, 8): cancelWake(.assistant)
            case (13, 165): cancelWake(.lifeLog)
            case (14, 4), (14, 8):
                if let id = try message.object()["uuid"] as? String { cancelWake(.recording, id: id) }
            case (19, 3), (19, 11):
                switch try CaptionEvent(message) {
                case .stop(let id), .pause(let id): cancelWake(.captions, id: id)
                default: break
                }
            case (23, 3), (23, 11):
                switch try AnswerEvent(message) {
                case .stop(let id), .pause(let id), .sync(let id, _): cancelWake(.answers, id: id)
                default: break
                }
            default: break
            }
        }
        guard message.type == 1 || message.type == 161, audio != nil,
            !wakes.isEmpty || !state.info.hasSettings || !state.info.hasCapabilities || restoringAccount,
            let request = try WakeRequest(frame, message, link: link)
        else { return false }
        if link == .ble, retryWakeOnBLE(frame) { return true }
        wakes.removeAll { $0.link == nil && $0.feature == request.feature }
        guard needsReports(request) else { return false }
        // One short-lived start per feature. Never enqueue audio or extend a deadline on a retransmission.
        if let existing = wakes.first(where: { $0.feature == request.feature }) {
            if existing.id != request.id { try declineWake(request) }
            return true
        }
        wakes.append(request)
        log("Waiting for initial reports before starting \(request.feature.rawValue)")
        if wakes.count == 1 { scheduleWakeCheck() }
        return true
    }

    private func needsReports(_ request: WakeRequest) -> Bool {
        let feature = request.feature
        let deviceSettings = !state.info.hasSettings
        switch feature {
        case .captions, .answers:
            let allowed =
                feature == .captions
                ? state.speech.preferences.permits(captionsOnly: request.captionsOnly) : state.answers.permitted
            let supported = feature == .captions ? state.info.supportsTranslation : state.info.supportsAnswers
            let checkingSupport = !supported && !state.info.hasCapabilities
            let accountMissing = state.account.email == nil || request.captionsOnly && state.account.voice == nil
            return allowed && (deviceSettings || checkingSupport || restoringAccount && accountMissing)
        case .recording: return state.recording.allowFromGlasses && deviceSettings
        case .assistant, .lifeLog:
            let allowed = feature == .assistant ? state.speech.preferences.allowAssistant : state.lifeLog.permitted
            return allowed
                && (deviceSettings
                    || restoringAccount && (state.account.email == nil || state.account.voice == nil))
        default: return false
        }
    }

    func cancelWake(_ feature: AudioFeature, id: String? = nil) {
        wakes.removeAll { $0.feature == feature && (id == nil || $0.id == id) }
        if wakes.isEmpty { wakeCheck?.cancel() }
    }

    private func scheduleWakeCheck() {
        wakeCheck?.cancel()
        guard let deadline = wakes.first?.deadline else { return }
        wakeCheck = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.drainWakes()
        }
    }

    func drainWakes(now: ContinuousClock.Instant = .now) {
        guard state.connection.ready, !wakes.isEmpty || rewind?.waitingUntil != nil else { return }
        resumePendingRewind(now: now)
        let pending = wakes
        wakes.removeAll()
        for request in pending {
            do {
                if now >= request.deadline {
                    try declineWake(request)
                    log("Expired \(request.feature.rawValue) request waiting for initial reports")
                } else if let link = request.link, !needsReports(request) {
                    let message = request.message
                    switch request.feature {
                    case .captions: try receiveCaption(message, on: link)
                    case .assistant: try receiveAssistant(message, on: link)
                    case .recording: try receiveRecording(message, on: link)
                    case .answers: try receiveAnswers(message, on: link)
                    case .lifeLog: try receiveLifeLog(message, on: link)
                    default: break
                    }
                } else {
                    wakes.append(request)
                }
            } catch { log("Dropped invalid \(request.feature.rawValue) start request") }
        }
        scheduleWakeCheck()
        publish()
    }

    private func declineWake(_ request: WakeRequest) throws {
        guard let link = request.link else { return }
        switch request.feature {
        case .assistant:
            sendSpeech(
                13, on: link, try AssistantWire.exit(3, error: "Try again when your glasses finish connecting."))
        case .lifeLog:
            sendSpeech(13, on: link, try LifeLogWire.stop(started: false))
        case .captions:
            if let id = request.id {
                sendSpeech(
                    19, on: link,
                    try CaptionWire.startResponse(id, code: 65, settings: state.speech.preferences.translation))
            }
        case .answers:
            if let id = request.id {
                sendSpeech(23, on: link, try AnswerWire.result(id, code: 4, settings: state.answers.settings))
            }
        case .recording:
            let start = try RecordingStart(request.message)
            sendSpeech(14, on: link, try start.message(result: 27))
        default: break
        }
    }
}

import Foundation

public struct RewindState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case idle, receiving, connecting, transcribing }
    public internal(set) var permitted = false
    public internal(set) var phase: Phase = .idle
    public internal(set) var text = ""
    public internal(set) var issue: String?
}

/// A request transcribes previously captured audio, so it never owns or shares a live microphone.
final class RewindSession {
    let token = UUID()
    let id: String
    let link: Link
    var window = RewindWindow()
    var replies: RewindText
    let feed = AudioFeed(capacity: RewindWindow.packetLimit + 1)
    var task: Task<Void, Never>?
    var timeout: Task<Void, Never>?
    var waitingUntil: ContinuousClock.Instant?
    var ready = false

    init(id: String, link: Link) {
        self.id = id
        self.link = link
        replies = RewindText(id: id)
    }
}

extension GlassesRuntime {
    private static let rewindKey = "rewind.authorizedGlasses"

    func restoreRewind(for peer: UUID) {
        state.rewind.permitted = defaults.string(forKey: Self.rewindKey) == peer.uuidString
    }

    public func allowRewind(_ enabled: Bool) {
        if enabled {
            guard let id = device?.peer.id, state.connection.ready, state.info.supportsRewind,
                state.account.email != nil
            else {
                state.rewind.issue = "Sign in and connect glasses with Live Rewind support."
                publish()
                return
            }
            defaults.set(id.uuidString, forKey: Self.rewindKey)
        } else {
            defaults.removeObject(forKey: Self.rewindKey)
            endRewind(.unavailable)
        }
        state.rewind.permitted = enabled
        state.rewind.issue = nil
        publish()
    }

    public func stopRewind() { endRewind(.unavailable) }

    func receiveRewind(_ message: Message, on link: Link) throws {
        if message.type == 4 {
            let body = try message.object()
            if let rewind, rewind.id == body["id"] as? String { endRewind() }
            return
        }
        guard message.type == 1 else { return }
        let packet = try RewindPacket(message)
        guard !completedRewinds.contains(packet.id) else { return }
        if rewind?.id != packet.id {
            endRewind()
            rewind = RewindSession(id: packet.id, link: link)
            state.rewind.phase = .receiving
            state.rewind.issue = nil
            state.rewind.text = ""
        }
        guard let session = rewind, session.link == link, !session.window.finished else { return }
        processRewind(session, adding: packet, now: .now)
    }

    func resumePendingRewind(now: ContinuousClock.Instant) {
        guard let rewind, rewind.waitingUntil != nil else { return }
        processRewind(rewind, adding: nil, now: now)
    }

    private func processRewind(
        _ session: RewindSession, adding packet: RewindPacket?, now: ContinuousClock.Instant
    ) {
        if let deadline = session.waitingUntil, now >= deadline {
            endRewind(.timeout)
            return
        }
        let accountReady = state.account.email != nil && state.account.voice != nil
        let deviceReady = state.info.microphone == true && state.info.model != nil
        guard state.rewind.permitted, accountReady || restoringAccount,
            deviceReady || (!state.info.hasSettings && state.info.microphone != false),
            state.info.supportsRewind || !state.info.hasCapabilities
        else {
            endRewind(.unavailable)
            state.rewind.issue = "Check Live Rewind permission, your voice language and microphone access."
            return
        }
        var packets: [RewindPacket] = []
        do {
            guard accountReady, deviceReady, state.info.supportsRewind, let language = state.account.voice,
                let model = state.info.model
            else {
                // On restoration even a complete clip can arrive before the first settings report.
                if let packet { _ = try session.window.accept(packet, hold: true) }
                if session.waitingUntil == nil {
                    let deadline = now.advanced(by: .seconds(5))
                    session.waitingUntil = deadline
                    setRewindDeadline(session, until: deadline)
                }
                return
            }
            if session.waitingUntil != nil {
                session.waitingUntil = nil
                packets = session.window.drain()
                session.timeout?.cancel()
                session.timeout = nil
            }
            if let packet { packets += try session.window.accept(packet) }
            if session.timeout == nil || session.window.finished {
                setRewindDeadline(session)
            }
            guard !packets.isEmpty else { return }
            if session.window.finished { beginCompletion(.rewind(session.token)) }
            for piece in packets {
                guard session.feed.send(piece.bytes, at: .now, last: piece.end) else {
                    return endRewind(.overflow)
                }
            }
            if session.task == nil { transcribeRewind(session, language: language, model: model) }
        } catch {
            endRewind(error)
        }
    }

    private func setRewindDeadline(
        _ session: RewindSession, until deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(30))
    ) {
        let token = session.token
        session.timeout?.cancel()
        session.timeout = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.rewindFailed(token, .timeout)
        }
    }

    private func transcribeRewind(_ session: RewindSession, language: String, model: String) {
        let token = session.token
        let feed = session.feed
        let plan = VoicePlan.rewind(language: language, task: session.id)
        state.rewind.phase = .connecting
        log("Live Rewind started")
        session.task = Task { [weak self, voice] in
            do {
                try Task.checkCancellation()
                try await voice.run(plan, model, feed) { [weak self] event in
                    await self?.rewindEvent(event, token)
                }
                await self?.rewindFailed(token, .network)
            } catch {
                if await self?.handleAccountExpiry(error) == true { return }
                await self?.rewindFailed(token, error as? VoiceFailure == .timedOut ? .timeout : .network)
            }
        }
    }

    private func rewindFailed(_ token: UUID, _ failure: RewindFailure) {
        guard !Task.isCancelled, rewind?.token == token else { return }
        endRewind(failure)
    }

    private func rewindEvent(_ event: VoiceEvent, _ token: UUID) {
        guard let session = rewind, session.token == token, state.rewind.permitted else { return }
        do {
            switch event {
            case .ready:
                session.ready = true
                state.rewind.phase = .transcribing
            case .dictation(let round, let text, let final) where session.ready:
                guard let packet = try session.replies.line(round: round, text: text, final: final) else { return }
                sendSpeech(29, on: session.link, packet)
                state.rewind.text = session.replies.lastText
            case .finished:
                guard session.ready, session.window.finished else {
                    endRewind(.network)
                    return
                }
                var receipt: UInt16?
                for message in try session.replies.finish() {
                    receipt = sendSpeech(29, on: session.link, message)
                }
                endRewind(after: receipt)
            default: return
            }
        } catch { endRewind(.network) }
        publish()
    }

    private func rememberRewind(_ id: String) {
        completedRewinds.append(id)
        if completedRewinds.count > 16 { completedRewinds.removeFirst() }
    }

    func rejectEarlyRewind(_ frame: Frame, on link: Link) {
        do {
            let packet = try RewindPacket(Message(decoding: frame.payload))
            guard !completedRewinds.contains(packet.id) else { return }
            rememberRewind(packet.id)
            let reason: RewindFailure = state.rewind.permitted ? .overflow : .unavailable
            sendSpeech(29, on: link, try reason.message(packet.id))
            state.rewind.issue = "Live Rewind couldn’t buffer the full clip while connecting."
        } catch {
            log("Dropped an invalid Live Rewind request during connection")
        }
    }

    func endRewind(_ failure: RewindFailure? = nil, after receipt: UInt16? = nil) {
        guard let session = rewind else { return }
        rewind = nil
        rememberRewind(session.id)
        session.feed.close()
        session.task?.cancel()
        session.timeout?.cancel()
        if let failure {
            sendSpeech(29, on: session.link, try failure.message(session.id))
            state.rewind.issue =
                switch failure {
                case .overflow: "Too many audio packets arrived out of order."
                case .timeout: "Live Rewind timed out."
                case .network: "Couldn’t transcribe the recent conversation."
                case .unavailable: nil
                }
        }
        endCompletion(.rewind(session.token), after: receipt)
        state.rewind.text = ""
        state.rewind.phase = .idle
        log("Live Rewind ended")
        publish()
    }
}

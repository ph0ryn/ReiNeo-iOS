import Foundation

/// One service connection. Only the runtime handles events and advances its retry policy.
final class VoiceJob {
    enum Attempt {
        case initial, firstRetry, lastRetry

        var delay: Duration? {
            switch self {
            case .initial: nil
            case .firstRetry: .milliseconds(600)
            case .lastRetry: .milliseconds(1800)
            }
        }
    }

    let id = UUID()
    let session: AudioSession
    let plan: VoicePlan
    private let task: Task<Void, Never>
    private var attempt: Attempt
    private(set) var retryGroup: UUID?
    private(set) var ready = false

    init(
        _ plan: VoicePlan, session: AudioSession, attempt: Attempt, retryGroup: UUID?, model: String,
        feed: AudioFeed, runtime: GlassesRuntime
    ) {
        self.session = session
        self.plan = plan
        self.attempt = attempt
        self.retryGroup = session.feature == .captions ? retryGroup ?? UUID() : nil
        task = Task { [weak runtime, id, retryGroup = self.retryGroup, voice = runtime.voice] in
            do {
                if let delay = attempt.delay { try await Task.sleep(for: delay) }
                try Task.checkCancellation()
                try await voice.run(plan, model, feed, retryGroup) { [weak runtime] event in
                    await runtime?.receiveVoice(event, for: session, job: id)
                }
                throw VoiceFailure.disconnected
            } catch {
                if await runtime?.handleAccountExpiry(error) == true { return }
                guard !Task.isCancelled else { return }
                await runtime?.voiceFailed(error, session, id)
            }
        }
    }

    func cancel() { task.cancel() }
    deinit { cancel() }

    func accept(_ event: VoiceEvent) -> Bool {
        if event == .ready {
            guard !ready else { return false }
            ready = true
            return true
        }
        guard ready else { return false }
        // A configuration reply alone is not recovery. A pong also covers a quiet room.
        switch event {
        case .pong, .caption, .transcript, .hint:
            attempt = .initial
            retryGroup = nil
            return event != .pong
        default: break
        }
        return true
    }

    func retry(after error: Error) -> Attempt? {
        let failure = error as? VoiceFailure
        guard failure == .disconnected || failure == .timedOut || error as? CloudError == .serviceUnavailable
        else { return nil }
        switch session.feature {
        case .captions, .teleprompter, .answers: break
        case .assistant where !ready: break
        default: return nil
        }
        switch attempt {
        case .initial: return .firstRetry
        case .firstRetry: return .lastRetry
        case .lastRetry: return nil
        }
    }
}

import Foundation

/// One outstanding timeout per session. The callback also checks cancellation on the runtime actor.
final class SessionDeadline {
    private var task: Task<Void, Never>?
    private(set) var end: ContinuousClock.Instant?

    func arm(after delay: Duration, fire: @escaping @Sendable () async -> Void) {
        arm(at: .now.advanced(by: delay), fire: fire)
    }

    func arm(at end: ContinuousClock.Instant, fire: @escaping @Sendable () async -> Void) {
        task?.cancel()
        self.end = end
        task = Task {
            do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            await fire()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        end = nil
    }

    deinit { task?.cancel() }
}

import Foundation
import Synchronization

struct VoiceActivity: Sendable, Equatable {
    let vpu: Bool
    let vad: Bool
}

/// A single consumer has a bounded queue. Revocation invalidates its buffered samples
/// immediately, even though an AsyncStream normally drains before finishing.
final class AudioFeed: AsyncSequence, Sendable {
    typealias Element = Data
    enum FeedError: Error, Equatable { case overrun, expired }
    private enum Status {
        case open, draining, closed
        case failed(FeedError)
    }
    struct Sample: Sendable {
        let received: ContinuousClock.Instant
        let bytes: Data
        let activity: VoiceActivity?
        let last: Bool
    }

    private let samples: AsyncStream<Sample>
    private let sender: AsyncStream<Sample>.Continuation
    private let status = Mutex(Status.open)

    init(capacity: Int) {
        (samples, sender) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(capacity))
    }

    deinit { sender.finish() }

    var isOpen: Bool {
        status.withLock {
            if case .open = $0 { return true }
            return false
        }
    }

    var canRead: Bool {
        status.withLock {
            switch $0 {
            case .open, .draining: true
            case .closed, .failed: false
            }
        }
    }

    fileprivate func next(_ sample: Sample?) throws -> Sample? {
        try Task.checkCancellation()
        return try status.withLock { state in
            switch state {
            case .closed: return nil
            case .failed(let reason): throw reason
            case .open, .draining:
                guard let sample else { return nil }
                guard sample.received.duration(to: .now) < .seconds(5) else {
                    state = .failed(.expired)
                    throw FeedError.expired
                }
                return sample
            }
        }
    }

    func send(_ bytes: Data, at time: ContinuousClock.Instant, activity: VoiceActivity? = nil, last: Bool = false)
        -> Bool
    {
        guard isOpen else { return false }
        switch sender.yield(Sample(received: time, bytes: bytes, activity: activity, last: last)) {
        case .enqueued:
            if last { sender.finish() }
            return true
        case .dropped:
            close(.overrun)
            return false
        case .terminated: return false
        @unknown default: return false
        }
    }

    /// The glasses ended input normally. Preserve the bounded queue until read or revoked.
    func finishInput() {
        status.withLock {
            if case .open = $0 { $0 = .draining }
        }
        sender.finish()
    }

    func close(_ error: FeedError? = nil) {
        status.withLock {
            switch $0 {
            case .open, .draining: $0 = error.map(Status.failed) ?? .closed
            case .closed, .failed: break
            }
        }
        sender.finish()
    }

    struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate let feed: AudioFeed
        fileprivate var samples: AsyncStream<Sample>.Iterator
        mutating func next() async throws -> Data? {
            try await nextSample()?.bytes
        }
        mutating func nextSample() async throws -> Sample? {
            let value = await samples.next()
            return try feed.next(value)
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(feed: self, samples: samples.makeAsyncIterator())
    }
}

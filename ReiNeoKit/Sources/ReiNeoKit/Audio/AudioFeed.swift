import Foundation
import Synchronization

/// A single consumer has a bounded queue. Revocation invalidates its buffered samples
/// immediately, even though an AsyncStream normally drains before finishing.
final class AudioFeed: AsyncSequence, Sendable {
    typealias Element = Data
    enum FeedError: Error, Equatable { case overrun, expired }
    private enum Status {
        case open, closed
        case failed(FeedError)
    }
    fileprivate struct Sample: Sendable {
        let received: ContinuousClock.Instant
        let bytes: Data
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

    fileprivate func next(_ sample: Sample?) throws -> Data? {
        try Task.checkCancellation()
        return try status.withLock { state in
            switch state {
            case .closed: return nil
            case .failed(let reason): throw reason
            case .open:
                guard let sample else { return nil }
                guard sample.received.duration(to: .now) < .seconds(5) else {
                    state = .failed(.expired)
                    throw FeedError.expired
                }
                return sample.bytes
            }
        }
    }

    func send(_ bytes: Data, at time: ContinuousClock.Instant) -> Bool {
        guard isOpen else { return false }
        switch sender.yield(Sample(received: time, bytes: bytes)) {
        case .enqueued: return true
        case .dropped:
            close(.overrun)
            return false
        case .terminated: return false
        @unknown default: return false
        }
    }

    func close(_ error: FeedError? = nil) {
        status.withLock {
            if case .open = $0 { $0 = error.map(Status.failed) ?? .closed }
        }
        sender.finish()
    }

    struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate let feed: AudioFeed
        fileprivate var samples: AsyncStream<Sample>.Iterator
        mutating func next() async throws -> Data? {
            let value = await samples.next()
            return try feed.next(value)
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(feed: self, samples: samples.makeAsyncIterator())
    }
}

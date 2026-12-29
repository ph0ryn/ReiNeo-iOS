import Foundation

public enum Connection: Sendable, Equatable {
    case unpaired
    case connecting(String)
    case connected(String)
}

public struct GlassesState: Sendable, Equatable {
    public internal(set) var connection: Connection = .unpaired

    public init() {}
}

public actor GlassesRuntime {
    public private(set) var state = GlassesState()
    private var observers: [UUID: AsyncStream<GlassesState>.Continuation] = [:]

    public init() {}

    public func updates() -> AsyncStream<GlassesState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<GlassesState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        continuation.yield(state)
        return stream
    }

    private func unsubscribe(_ id: UUID) {
        observers.removeValue(forKey: id)
    }
}

import Foundation
import Network

enum MuseConnectionError: Error {
    case noAddress, disconnected
}

struct MuseRead: Sendable {
    var bytes: Data
    var end: Bool
}

protocol MuseStream: Sendable {
    func send(_ bytes: Data) async throws
    func read(maximum: Int) async throws -> MuseRead
    func cancel()
}

struct MuseConnector: Sendable {
    let open: @Sendable (MuseDestination) async throws -> any MuseStream
    var network: @Sendable () -> AsyncStream<Bool> = { AsyncStream { $0.finish() } }

    private static func changes() -> AsyncStream<Bool> {
        AsyncStream(bufferingPolicy: .bufferingNewest(4)) { subscription in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in subscription.yield(path.status != .unsatisfied) }
            subscription.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: .global(qos: .utility))
        }
    }

    static let live = Self(
        open: { service in
            let addresses = try await service.addresses()
            for host in addresses {
                try Task.checkCancellation()
                let tcp = NWProtocolTCP.Options()
                tcp.connectionTimeout = 10
                tcp.noDelay = true
                let socket = MuseSocket(
                    NWConnection(host: host, port: .https, using: NWParameters(tls: nil, tcp: tcp)))
                do {
                    try await socket.start()
                    return socket
                } catch {
                    socket.cancel()
                    try Task.checkCancellation()
                }
            }
            throw MuseConnectionError.disconnected
        }, network: changes)
}

final class MuseSocket: MuseStream {
    private let connection: NWConnection

    init(_ connection: NWConnection) { self.connection = connection }

    func start() async throws {
        let (signals, ready) = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.yield()
                ready.finish()
            case .failed(let error), .waiting(let error): ready.finish(throwing: error)
            case .cancelled: ready.finish(throwing: CancellationError())
            default: break
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
        try await withTaskCancellationHandler {
            var iterator = signals.makeAsyncIterator()
            guard try await iterator.next() != nil else { throw MuseConnectionError.disconnected }
            try Task.checkCancellation()
        } onCancel: {
            self.cancel()
        }
    }

    func send(_ bytes: Data) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
                connection.send(
                    content: bytes,
                    completion: .contentProcessed { error in
                        if let error { result.resume(throwing: error) } else { result.resume() }
                    })
            }
        } onCancel: {
            self.cancel()
        }
    }

    func read(maximum: Int) async throws -> MuseRead {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { bytes, _, final, error in
                    if let error {
                        result.resume(throwing: error)
                    } else if final || bytes?.isEmpty == false {
                        result.resume(returning: MuseRead(bytes: bytes ?? Data(), end: final))
                    } else {
                        result.resume(throwing: MuseConnectionError.disconnected)
                    }
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() { connection.cancel() }
}

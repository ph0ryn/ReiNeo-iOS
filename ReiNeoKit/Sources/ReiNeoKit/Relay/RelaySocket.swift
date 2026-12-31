import Foundation
import Network
import Security
import Synchronization

/// Length-prefixed TLS-PSK JSON transport for single request/response exchanges.
package final class RelaySocket: Sendable {
    private let connection: NWConnection
    private static let maximum = RelayProtocol.maxFrameBytes

    package static func parameters(
        key: Data, localEndpoint: NWEndpoint? = nil, interface: NWInterface? = nil
    ) -> NWParameters {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        let identity = Data(RelayProtocol.pskIdentity.utf8)
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let label = identity.withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(security, secret as __DispatchData, label as __DispatchData)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(
            security, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        tcp.noDelay = true
        let params = NWParameters(tls: options, tcp: tcp)
        if let localEndpoint { params.requiredLocalEndpoint = localEndpoint }
        if let interface { params.requiredInterface = interface }
        return params
    }

    package convenience init(pairing: RelayPairing) throws {
        guard let port = NWEndpoint.Port(rawValue: pairing.port) else { throw RelayError.invalidPort }
        self.init(NWConnection(host: .init(pairing.address), port: port, using: Self.parameters(key: pairing.key)))
    }

    package init(_ connection: NWConnection) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .waiting, .failed: connection?.cancel()
            default: break
            }
        }
        connection.start(queue: .global(qos: .utility))
    }

    package var currentPath: NWPath? { connection.currentPath }

    package func cancel() { connection.cancel() }

    /// A single-request peer has nothing left to send. A read observes EOF even while we wait for logs.
    func watchForDisconnect(_ closed: @escaping @Sendable () -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in closed() }
    }

    package func send<Message: Encodable>(_ message: Message) async throws {
        let body = try RelayProtocol.encoder().encode(message)
        guard (1...Self.maximum).contains(body.count) else { throw RelayError.invalidPacket }
        var length = UInt32(body.count).bigEndian
        var data = withUnsafeBytes(of: &length) { Data($0) }
        data.append(body)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(
                    content: data,
                    completion: .contentProcessed { error in
                        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                    })
            }
        } onCancel: {
            self.cancel()
        }
    }

    package func receive<Message: Decodable>(_ type: Message.Type = Message.self) async throws -> Message {
        try await withTaskCancellationHandler {
            let header = try await readExactly(4)
            let total = header.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...Self.maximum).contains(total) else { throw RelayError.invalidPacket }
            let body = try await readExactly(total)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            return try decoder.decode(Message.self, from: body)
        } onCancel: {
            self.cancel()
        }
    }

    package func withTimeout<T: Sendable>(
        _ duration: Duration, operation: @Sendable () async throws -> T
    ) async throws -> T {
        let expired = Mutex(false)
        let timer = Task {
            try await Task.sleep(for: duration)
            expired.withLock { $0 = true }
            self.cancel()
        }
        defer { timer.cancel() }
        do {
            return try await operation()
        } catch {
            if expired.withLock({ $0 }) { throw RelayError.timeout }
            throw error
        }
    }

    package func sendAndReceive(
        _ request: RelayRequest, timeout: Duration = .seconds(15)
    ) async throws -> RelayResponse {
        defer { self.cancel() }
        return try await withTimeout(timeout) {
            try await self.send(request)
            return try await self.receive(RelayResponse.self).validated(for: request)
        }
    }

    private func readExactly(_ count: Int) async throws -> Data {
        var result = Data()
        while result.count < count {
            try Task.checkCancellation()
            let remaining = count - result.count
            let fragment = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Data, Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { bytes, _, _, error in
                    if let bytes, !bytes.isEmpty {
                        continuation.resume(returning: bytes)
                    } else if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(throwing: RelayError.disconnected)
                    }
                }
            }
            result.append(fragment)
        }
        return result
    }
}

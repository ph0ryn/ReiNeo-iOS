import Foundation
import Network
import Security

/// One reader per TLS stream. Each send is a single length-prefixed Network.framework write.
package final class RelaySocket: Sendable {
    private let connection: NWConnection
    private static let maximum = 256 * 1024

    package static func parameters(key: Data) -> NWParameters {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        let identity = Data("dev.ph0ryn.ReiNeo.mac/1".utf8)
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let label = identity.withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(security, secret as __DispatchData, label as __DispatchData)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(
            security, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        return NWParameters(tls: options, tcp: tcp)
    }

    convenience init(config: RelayConfig) {
        self.init(
            NWConnection(
                host: .init(config.address), port: .init(rawValue: config.port)!,
                using: Self.parameters(key: config.key)))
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

    package func cancel() { connection.cancel() }

    package func send(_ message: RelayMessage) async throws {
        let body = try JSONEncoder().encode(message)
        guard body.count <= Self.maximum else { throw RelayError.invalidPacket }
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

    package func receive() async throws -> RelayMessage {
        try await withTaskCancellationHandler {
            let header = try await readExactly(4)
            let total = header.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...Self.maximum).contains(total) else { throw RelayError.invalidPacket }
            let body = try await readExactly(total)
            return try JSONDecoder().decode(RelayMessage.self, from: body)
        } onCancel: {
            self.cancel()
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

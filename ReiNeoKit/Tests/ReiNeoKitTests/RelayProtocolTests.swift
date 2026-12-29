import Foundation
import Network
import Testing

@testable import ReiNeoKit

struct RelayProtocolTests {
    let key = Data(0..<32)
    @Test func provisioningIsLimitedToTheTailnetAndNeverAcceptsShortKeys() throws {
        for address in [
            "192.168.0.1", "100.63.255.1", "100.128.0.1", "100.100.100.100", "100.70.1.1/2",
            "127.0.0.1", "example.net", "100.999.0.3", "100.70.1.004",
        ] {
            #expect(throws: RelayError.invalidAddress) { try RelayConfig(address: address, port: 34100, key: key) }
        }
        #expect(throws: RelayError.invalidKey) {
            try RelayConfig(address: "100.82.7.8", port: 34100, key: Data([1]))
        }
        let config = try RelayConfig(address: "100.65.7.8", port: 34100, key: key)
        #expect(try JSONDecoder().decode(RelayConfig.self, from: JSONEncoder().encode(config)) == config)
        let invalid = Data(#"{"address":"localhost","port":34100,"key":"AA=="}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(RelayConfig.self, from: invalid) }
    }

    @Test func aMacCommandCannotOutliveItsConnectionOrBeExecutedTwice() throws {
        let id = UUID()
        var session = RelayControl()
        let command = RelayCommand(connection: id, link: .ble, bytes: Data([1, 2]))
        #expect(session.accept(command, active: nil, mfi: false) == .stale)
        #expect(session.accept(command, active: UUID(), mfi: false) == .stale)
        #expect(session.accept(command, active: id, mfi: false) == .accepted)
        #expect(session.accept(command, active: id, mfi: false) == .duplicate)
        #expect(
            session.accept(.init(connection: id, link: .mfi, bytes: Data([1])), active: id, mfi: false) == .noLink)
        #expect(
            session.accept(.init(connection: id, link: .ble, bytes: Data()), active: id, mfi: false) == .invalid)
        let old = RelayCommand(connection: id, link: .ble, bytes: Data([5]), issued: .now.addingTimeInterval(-30))
        #expect(session.accept(old, active: id, mfi: false) == .expired)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func authenticatedLoopbackCarriesCommandsAndReceipts(matchingKeys: Bool) async throws {
        let params = RelaySocket.parameters(key: key)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        defer { listener.cancel() }
        let (ports, ready) = AsyncThrowingStream<NWEndpoint.Port, Error>.makeStream()
        let (inbound, connections) = AsyncStream<NWConnection>.makeStream()
        listener.stateUpdateHandler = { status in
            switch status {
            case .ready:
                if let port = listener.port {
                    ready.yield(port)
                    ready.finish()
                }
            case .failed(let error): ready.finish(throwing: error)
            default: break
            }
        }
        listener.newConnectionHandler = { con in connections.yield(con) }
        listener.start(queue: .global())
        var iterator = ports.makeAsyncIterator()
        let item = try await iterator.next()
        let port = try #require(item)
        let clientKey = matchingKeys ? key : Data(repeating: 0xdd, count: 32)
        let client = RelaySocket(
            NWConnection(host: .ipv4(.loopback), port: port, using: RelaySocket.parameters(key: clientKey)))
        defer { client.cancel() }
        var peer = inbound.makeAsyncIterator()
        let next = await peer.next()
        let server = try RelaySocket(#require(next))
        defer { server.cancel() }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            Issue.record("Local TLS exchange timed out")
            client.cancel()
            server.cancel()
        }
        defer { deadline.cancel() }
        let command = RelayCommand(connection: UUID(), link: .ble, bytes: Data(repeating: 7, count: 65537))
        if !matchingKeys {
            await #expect(throws: (any Error).self) {
                try await server.send(.write(command))
                _ = try await client.receive()
            }
            return
        }
        try await server.send(.write(command))
        let received = try await client.receive()
        #expect(received == .write(command))
        try await client.send(.receipt(command.id))
        try await client.send(.ping(3))
        #expect(try await server.receive() == .receipt(command.id))
        #expect(try await server.receive() == .ping(3))
    }
}

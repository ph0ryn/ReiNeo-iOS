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

    private func loopback(
        onConnect: @escaping @Sendable (NWConnection) -> Void
    ) async throws -> (NWListener, NWEndpoint.Port) {
        let params = RelaySocket.parameters(key: key)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let (ports, ready) = AsyncThrowingStream<NWEndpoint.Port, Error>.makeStream()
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
        listener.newConnectionHandler = onConnect
        listener.start(queue: .global())
        var iterator = ports.makeAsyncIterator()
        let item = try await iterator.next()
        return try (listener, #require(item))
    }

    private func recorded(_ inputs: AsyncStream<RelayInput>, runtime: GlassesRuntime) async throws -> [TraceRecord] {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "trace.sqlite")
        let (listener, port) = try await loopback { $0.cancel() }
        defer { listener.cancel() }
        let agent = RelayAgent(runtime: runtime, file: file) { config in
            RelaySocket(NWConnection(host: .ipv4(.loopback), port: port, using: RelaySocket.parameters(key: config.key)))
        }
        await agent.process(inputs)
        return try TraceJournal(file: file).pending(limit: 10)
    }

    @Test(.timeLimit(.minutes(1)))
    func diagnosticsKeepTheirOriginalContentAndOnlyQueueWhileForwarding() async throws {
        let runtime = GlassesRuntime()
        let (inputs, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        let config = try RelayConfig(address: "100.82.7.8", port: 34938, key: key)
        let message = "Authorization: Bearer fixture"
        await runtime.applyMac(.init(config: config, control: false, logs: true))
        await runtime.recordDiagnostic(message)
        let event = try #require(await runtime.state.diagnostics.last)
        #expect(event.message == message)
        await runtime.applyMac(nil)
        await runtime.recordDiagnostic("accessToken=local")
        #expect(await runtime.state.diagnostics.last?.message == "accessToken=local")
        writer.finish()
        let records = try await recorded(inputs, runtime: runtime)
        #expect(records.map(\.id) == [event.id])
        #expect(records.first?.kind == .diagnostic)
        #expect(records.first?.text == message)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func splitFramesSurviveControlChangesOnlyWhileForwardingStaysOn(continuous: Bool) async throws {
        let runtime = GlassesRuntime()
        let config = try RelayConfig(address: "100.82.7.8", port: 34938, key: key)
        let id = UUID()
        let frame = try Frame(number: 4, bus: 15, payload: GlassesSettingsTests().status.encoded).encode()
        let (inputs, writer) = AsyncStream<RelayInput>.makeStream()
        writer.yield(.configure(UUID(), .init(config: config, control: false, logs: true)))
        writer.yield(.glasses(id, false))
        writer.yield(.bytes(id, .ble, .received, frame.prefix(4), .now))
        if !continuous { writer.yield(.configure(UUID(), .init(config: config, control: false, logs: false))) }
        writer.yield(.configure(UUID(), .init(config: config, control: true, logs: true)))
        writer.yield(.bytes(id, .ble, .received, Data(frame.dropFirst(4)), .now))
        writer.finish()
        let records = try await recorded(inputs, runtime: runtime)
        #expect(!records.isEmpty)
        if continuous {
            #expect(records.compactMap(\.bytes).reduce(Data(), +) == frame)
            #expect(records.map(\.kind) == [.received, .received])
        } else {
            #expect(records.allSatisfy { $0.kind == .omitted && $0.bytes == nil })
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func authenticatedLoopbackCarriesCommandsAndReceipts(matchingKeys: Bool) async throws {
        let (inbound, connections) = AsyncStream<NWConnection>.makeStream()
        let (listener, port) = try await loopback { connections.yield($0) }
        defer { listener.cancel() }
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

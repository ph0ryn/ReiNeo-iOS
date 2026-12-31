import Foundation
import Network
import Testing

@testable import ReiNeoKit

struct RelayProtocolTests {
    let key = Data(0..<32)

    @Test(arguments: [Link.ble, .mfi])
    func sendArgumentsPreserveWireSpellingAndFitInOneFrame(link: Link) throws {
        for argument in [link.rawValue.lowercased(), link.rawValue.uppercased(), link.rawValue] {
            #expect(Link(relayArgument: argument) == link)
        }
        #expect(Link(relayArgument: "wifi") == nil)
        let bytes = Data(repeating: 0xff, count: RelayProtocol.maxSendBytes)
        let request = RelayRequest(op: .send(link: link, bytes: bytes))
        let body = try RelayProtocol.encoder().encode(request)
        #expect(body.count <= RelayProtocol.maxFrameBytes)
        let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(fields["link"] as? String == (link == .ble ? "BLE" : "MFi"))
        #expect(try JSONDecoder().decode(RelayRequest.self, from: body) == request)
    }

    @Test func mismatchedRepliesCannotAcknowledgeARequest() throws {
        let send = RelayRequest(op: .send(link: .mfi, bytes: Data([1])))
        let logs = RelayRequest(id: send.id, op: .logs(after: .now, limit: nil))
        let queued = RelayResponse(id: send.id, result: .queued(connection: UUID(), link: .mfi, bytes: 1))
        let cursor = LogCursor(generation: UUID(), sequence: 0)
        let page = LogsPage(generation: cursor.generation, records: [], next: cursor, hasMore: false, dropped: 0)
        let reply = RelayResponse(id: logs.id, result: .logs(page))
        #expect(try queued.validated(for: send) == queued)
        #expect(try reply.validated(for: logs) == reply)
        #expect(throws: RelayError.invalidPacket) { try queued.validated(for: logs) }
        #expect(throws: RelayError.invalidPacket) { try reply.validated(for: send) }
        #expect(throws: RelayError.invalidPacket) {
            try RelayResponse(id: UUID(), result: queued.result).validated(for: send)
        }
        #expect(throws: RelayError.invalidPacket) {
            try RelayResponse(id: send.id, result: .queued(connection: UUID(), link: .ble, bytes: 1)).validated(for: send)
        }
        #expect(throws: RelayError.invalidPacket) {
            try RelayResponse(id: send.id, result: .queued(connection: UUID(), link: .mfi, bytes: 2)).validated(for: send)
        }
        let rejected = RelayResponse(id: send.id, result: .error(code: .disabled, message: "Off", resume: nil))
        #expect(try rejected.validated(for: send) == rejected)
        #expect(try rejected.validated(for: logs) == rejected)
    }

    @Test func pairingValidationIsLimitedToTailscaleAnd32ByteKeys() throws {
        for address in [
            "192.168.0.1", "100.63.255.1", "100.128.0.1", "100.100.100.100", "100.70.1.1/2",
            "127.0.0.1", "example.net", "100.999.0.3", "100.70.1.004",
        ] {
            #expect(throws: RelayError.invalidAddress) {
                try RelayPairing(address: address, port: 33967, key: key)
            }
        }
        #expect(throws: RelayError.invalidKey) {
            try RelayPairing(address: "100.82.7.8", port: 33967, key: Data([1]))
        }
        #expect(throws: RelayError.invalidPort) {
            try RelayPairing(address: "100.82.7.8", port: 80, key: key)
        }
        #expect(throws: RelayError.invalidPort) {
            try RelayPairing(address: "100.82.7.8", port: 33968, key: key)
        }
        #expect(throws: RelayError.incompatible) {
            try RelayPairing(version: 1, address: "100.82.7.8", port: 33967, key: key)
        }
        let pairing = try RelayPairing(address: "100.65.7.8", port: 33967, key: key)
        let decoded = try JSONDecoder().decode(RelayPairing.self, from: JSONEncoder().encode(pairing))
        #expect(decoded == pairing)
        let invalid = Data(#"{"version":2,"address":"localhost","port":33967,"key":"AA=="}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(RelayPairing.self, from: invalid) }
    }

    @Test func tailscaleNetworkResolvesUnambiguousInterfacesAndFiltersEndpoints() throws {
        let one = TailscaleInterface(name: "utun4", index: 12, address: "100.80.1.2")
        let two = TailscaleInterface(name: "utun5", index: 13, address: "100.90.1.2")
        #expect(TailscaleNetwork.resolve([]) == .none)
        #expect(TailscaleNetwork.resolve([one]) == .found(one))
        #expect(TailscaleNetwork.resolve([one, two]) == .ambiguous([one, two]))
        #expect(try TailscaleNetwork.selectedInterface([one]) == one)
        #expect(throws: RelayBindError.self) { try TailscaleNetwork.selectedInterface([]) }
        #expect(throws: RelayBindError.self) { try TailscaleNetwork.selectedInterface([one, two]) }

        let allowed = NWEndpoint.hostPort(host: .ipv4(try #require(IPv4Address("100.100.1.5"))), port: 50000)
        let dns = NWEndpoint.hostPort(host: .ipv4(try #require(IPv4Address("100.100.100.100"))), port: 50000)
        let lan = NWEndpoint.hostPort(host: .ipv4(try #require(IPv4Address("192.168.1.10"))), port: 50000)
        let loopback = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 50000)
        #expect(TailscaleNetwork.isAllowedRemote(allowed))
        #expect(!TailscaleNetwork.isAllowedRemote(dns))
        #expect(!TailscaleNetwork.isAllowedRemote(lan))
        #expect(!TailscaleNetwork.isAllowedRemote(loopback))
    }

    @Test func logsRequireAnExplicitWaitOnTheWire() throws {
        let message = Data(
            #"{"version":\#(RelayProtocol.version),"id":"\#(UUID())","op":"logs","after":"now"}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(RelayRequest.self, from: message) }
    }

    @Test func cursorParsingAndRequestResponseRoundTrip() throws {
        let gen = UUID()
        let cursor = LogCursor(generation: gen, sequence: 42)
        #expect(LogCursor(parsing: "\(gen.uuidString):42") == cursor)
        #expect(LogCursor(parsing: "not-a-uuid:1") == nil)
        #expect(LogCursor(parsing: "\(gen.uuidString):-1") == nil)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970

        let sendReq = RelayRequest(op: .send(link: .mfi, bytes: Data([0xde, 0xad, 0xbe, 0xef])))
        #expect(try decoder.decode(RelayRequest.self, from: encoder.encode(sendReq)) == sendReq)

        let logsReq = RelayRequest(op: .logs(after: .cursor(cursor), limit: 50, waitMs: 20_000))
        #expect(try decoder.decode(RelayRequest.self, from: encoder.encode(logsReq)) == logsReq)

        let nowReq = RelayRequest(op: .logs(after: .now, limit: nil))
        #expect(try decoder.decode(RelayRequest.self, from: encoder.encode(nowReq)) == nowReq)

        let queued = RelayResponse(id: sendReq.id, result: .queued(connection: UUID(), link: .mfi, bytes: 4))
        #expect(try decoder.decode(RelayResponse.self, from: encoder.encode(queued)) == queued)

        let error = RelayResponse(
            id: logsReq.id,
            result: .error(code: .cursorExpired, message: "Expired", resume: cursor))
        #expect(try decoder.decode(RelayResponse.self, from: encoder.encode(error)) == error)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false], [Link.ble, .mfi])
    func authenticatedLoopbackExchangesRequestsOnlyWithMatchingPSK(matchingKeys: Bool, link: Link) async throws {
        let params = RelaySocket.parameters(
            key: key, localEndpoint: .hostPort(host: .ipv4(.loopback), port: .any))
        let listener = try NWListener(using: params)
        defer { listener.cancel() }

        let (inbound, connections) = AsyncStream<NWConnection>.makeStream()
        let (ports, ready) = AsyncThrowingStream<NWEndpoint.Port, Error>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if let port = listener.port {
                    ready.yield(port)
                    ready.finish()
                }
            case .failed(let error): ready.finish(throwing: error)
            default: break
            }
        }
        listener.newConnectionHandler = { connections.yield($0) }
        listener.start(queue: .global())

        var portIterator = ports.makeAsyncIterator()
        let port = try #require(try await portIterator.next())

        let clientKey = matchingKeys ? key : Data(repeating: 0xdd, count: 32)
        let client = RelaySocket(
            NWConnection(host: .ipv4(.loopback), port: port, using: RelaySocket.parameters(key: clientKey)))
        defer { client.cancel() }

        var peer = inbound.makeAsyncIterator()
        let server = try RelaySocket(#require(await peer.next()))
        defer { server.cancel() }

        let bytes = Data(repeating: 0xff, count: RelayProtocol.maxSendBytes)
        let request = RelayRequest(op: .send(link: link, bytes: bytes))
        if !matchingKeys {
            await #expect(throws: (any Error).self) {
                try await client.withTimeout(.seconds(5)) {
                    try await client.send(request)
                    _ = try await server.receive(RelayRequest.self)
                }
            }
            return
        }

        let response = RelayResponse(id: request.id, result: .queued(connection: UUID(), link: link, bytes: bytes.count))
        async let serverRoundTrip: RelayRequest = server.withTimeout(.seconds(5)) {
            let incoming = try await server.receive(RelayRequest.self)
            try await server.send(response)
            return incoming
        }
        let reply = try await client.sendAndReceive(request, timeout: .seconds(5))
        let received = try await serverRoundTrip
        #expect(received == request)
        #expect(reply == response)
    }
}

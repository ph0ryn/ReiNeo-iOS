import CryptoKit
import Foundation
import Testing

@testable import ReiNeoKit

/// Exercise the same handshake and dispatch path as a registered peripheral.
struct ConnectedGlasses {
    let runtime: GlassesRuntime
    init(runtime: GlassesRuntime = GlassesRuntime(), peer: Peer = Peer(id: UUID(), name: "RayNeo")) {
        self.runtime = runtime
        self.peer = peer
    }
    let peer: Peer
    let id = UUID()
    var inputTime: ContinuousClock.Instant?

    func input(_ value: DeviceSession.Input) async {
        await runtime.handle(.input(id, value, receivedAt: inputTime ?? .now))
    }

    struct CompletionChanges: Equatable {
        var began: [SpeechCompletion] = []
        var ended: [SpeechCompletion] = []
        var isEmpty: Bool { began.isEmpty && ended.isEmpty }
    }

    func completionChanges() async -> CompletionChanges {
        let marker = UUID()
        await runtime.request(.stopLocation(marker))
        var changes = CompletionChanges()
        for await command in runtime.output {
            if case .stopLocation(marker) = command { break }
            if case .beginCompletion(let job) = command { changes.began.append(job) }
            if case .endCompletion(let job) = command { changes.ended.append(job) }
        }
        return changes
    }

    func connect() async throws {
        try await open()
        try await authenticate()
    }

    func open() async throws {
        let client = Data([2, 4, 6, 8, 10, 12])
        let address = Data([2, 3, 4, 5, 6, 7])
        let record = Registration(id: peer.id, name: peer.name, address: address, client: client, confirmed: true)
        try await runtime.restorePairing(registration: record, client: record.client)
        await runtime.handle(.opened(id, peer))
    }

    func authenticate() async throws {
        try await proveRegistration()
        try #require(await runtime.state.connection.ready)
    }

    func proveRegistration() async throws {
        let client = Data([2, 4, 6, 8, 10, 12])
        let address = Data([2, 3, 4, 5, 6, 7])
        let status = address + [2] + client
        await input(.status(status))
        await input(.subscribed)
        let nonce = Data([1, 2, 3, 4])
        let salt = Data([7, 18, 200, 173, 39, 116, 65, 149, 222, 95, 161, 234, 109, 2, 95, 184])
        let digest = SHA256.hash(data: nonce + client + address + salt)
        let identity = TLV(0x11, TLV(17, address).encoded)
        let proof = TLV(0x19, TLV(16, nonce).encoded + TLV(17, digest).encoded)
        try await receive(16, identity.encoded)
        try await receive(16, proof.encoded)
        await input(.status(status))
    }

    func receive(_ bus: UInt8, _ bytes: Data, on link: Link = .ble) async throws {
        let data = try Frame(number: 0, bus: bus, payload: bytes).encode()
        await input(.bytes(link, data))
    }

    func messages(on bus: UInt8, link: Link = .ble) async throws -> [Message] {
        try await frames(on: bus, link: link).map { try Message(decoding: $0.payload) }
    }

    func frames(
        on bus: UInt8, link: Link = .ble, until received: ((Frame) throws -> Bool)? = nil
    ) async throws -> [Frame] {
        // A real stopScan can precede the first pairing frame.
        let marker = UUID()
        if received == nil { await runtime.request(.stopLocation(marker)) }
        var decoder = FrameDecoder()
        var messages: [Frame] = []
        for await command in runtime.output {
            if case .stopLocation(marker) = command { break }
            guard case .write(id, link, let bytes, _) = command else { continue }
            for result in decoder.append(bytes) {
                let frame = try result.get()
                guard frame.bus == bus, !frame.isAck else { continue }
                messages.append(frame)
                if try received?(frame) == true { return messages }
            }
        }
        return messages
    }
}

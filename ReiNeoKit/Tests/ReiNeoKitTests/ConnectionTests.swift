import Foundation
import Testing
@testable import ReiNeoKit

struct ConnectionTests {
    let peer = Peer(id: UUID(), name: "RayNeo")
    let address = Data([2,3,4,5,6,7])

    @Test func anExplicitReconnectResetsTheSessionAndIgnoresOldBytes() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.reconnect()
        #expect(await runtime.state.connection == .connecting(glasses.peer.name))
        try await glasses.receive(15, GlassesSettingsTests().status.encoded)
        #expect(await runtime.state.info.battery == nil)
        await runtime.handle(.closed(glasses.id, "Previous connection"))
        #expect(await runtime.state.connection == .connecting(glasses.peer.name))
    }

    @Test func transientConnectionFailuresRetryOnlyRegisteredGlasses() async {
        let runtime = GlassesRuntime()
        let saved = Registration(id: peer.id, name: peer.name, address: address, client: address, confirmed: true)
        await runtime.restore(saved)
        await runtime.handle(.failed(peer, "Timed out"))
        #expect(await runtime.state.retryAt != nil)
        await runtime.reconnect()
        #expect(await runtime.state.retryAt == nil)
        await runtime.handle(.opened(UUID(), peer))
        await runtime.handle(.unavailable("Bluetooth is off"))
        #expect(await runtime.state.retryAt == nil)
        #expect(await runtime.state.connection == .disconnected(peer.name))
        await runtime.handle(.available)
        #expect(await runtime.state.connection == .connecting(peer.name))
    }

    @Test func aStaleAccessoryCannotSendReportsThroughANewBLESession() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let report = GlassesSettingsTests().status
        try await glasses.receive(15, report.encoded, on: .mfi)
        #expect(await glasses.runtime.state.info.battery == nil)
        await glasses.runtime.handle(.accessory(glasses.id, .connected("test")))
        try await glasses.receive(15, report.encoded, on: .mfi)
        #expect(await glasses.runtime.state.info.battery == 91)
        #expect(await glasses.runtime.state.mfiVerified)
        await glasses.runtime.handle(.accessory(glasses.id, .disconnected))
        #expect(await glasses.runtime.state.connection.ready)
        #expect(await !glasses.runtime.state.mfiVerified)
    }

    @Test func restorationDoesNotChooseAnUnknownPeer() async {
        let runtime = GlassesRuntime()
        await runtime.handle(.opened(UUID(), peer))
        #expect(await runtime.state.connection == .unpaired)
    }

    @Test func aStaleDisconnectCannotTearDownANewConnection() async {
        let runtime = GlassesRuntime()
        let old = UUID()
        let new = UUID()
        let saved = Registration(id: peer.id, name: peer.name, address: address, client: address, confirmed: true)
        await runtime.restore(saved)
        await runtime.handle(.opened(old, peer))
        await runtime.handle(.opened(new, peer))
        await runtime.handle(.closed(old, "Old connection"))
        await runtime.handle(.input(old, .status(address + [0] + address)))
        #expect(await runtime.state.connection == .authenticating(peer.name))
        #expect(await runtime.state.issue == nil)
        await runtime.handle(.input(new, .status(address + [2] + Data(count:6))))
        #expect(await runtime.state.issue == PairingError.differentOwner.localizedDescription)
        #expect(await runtime.state.connection == .disconnected(peer.name))
    }

    @Test func bluetoothWriteQueuePreservesFrameOrderAndStopsOnBackpressure() throws {
        var queue = WriteQueue()
        try queue.append(Data(0...8))
        try queue.append(Data([12,13]))
        #expect(queue.prefix(4) == Data(0...3))
        queue.consume(3)
        #expect(queue.prefix(4) == Data(3...6))
        queue.consume(4)
        #expect(queue.prefix(4) == Data([7,8]))
        queue.consume(2)
        #expect(queue.prefix(4) == Data([12,13]))
        queue.consume(2)
        #expect(queue.prefix(4) == nil)
        #expect(throws: WireError.tooLarge) { try queue.append(Data(count: 1048577)) }
        #expect(queue.prefix(4) == nil)
    }
}

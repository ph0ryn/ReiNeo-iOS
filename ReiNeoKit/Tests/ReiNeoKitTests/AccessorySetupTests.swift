import Foundation
import Testing

@testable import ReiNeoKit

struct AccessorySetupTests {
    func registered(_ g: ConnectedGlasses) async {
        let registration = Registration(
            id: g.peer.id, name: g.peer.name, address: Data([2, 3, 4, 5, 6, 7]),
            client: Data([2, 4, 6, 8, 10, 12]), confirmed: true)
        await g.runtime.restore(registration)
        await g.runtime.handle(.failed(g.peer, "Not connected"))
    }

    @Test func systemSelectionCanOnlyFinishAfterTheRegisteredGlassesProveTheirIdentity() async throws {
        let g = ConnectedGlasses()
        await registered(g)
        let setup = Task { try await g.runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await g.runtime.state.retryAt != nil, ContinuousClock.now < deadline { await Task.yield() }
        await g.runtime.handle(.opened(g.id, g.peer))
        try await g.authenticate()
        #expect(try await setup.value == Data([2, 3, 4, 5, 6, 7]))
        #expect(await g.runtime.state.connection.ready)
    }

    @Test func anIOSPickerSelectionCannotReplaceTheRegisteredGlasses() async {
        let g = ConnectedGlasses()
        await registered(g)
        await #expect(throws: PairingError.differentGlasses) {
            try await g.runtime.setUpAccessory(id: UUID(), name: g.peer.name)
        }
        #expect(await g.runtime.state.connection.name == g.peer.name)
    }

    @Test func cancellingIOSPickerDropsTheOutstandingSelectionAndRejectsTheLateConnection() async throws {
        let g = ConnectedGlasses()
        let setup = Task { try await g.runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await g.runtime.state.connection == .unpaired, ContinuousClock.now < deadline { await Task.yield() }
        #expect(await g.runtime.state.connection == .connecting(g.peer.name))
        setup.cancel()
        await #expect(throws: CancellationError.self) { try await setup.value }
        #expect(await g.runtime.state.connection == .unpaired)
        await g.runtime.handle(.opened(g.id, g.peer))
        #expect(await g.runtime.state.connection == .unpaired)
    }
}

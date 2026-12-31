import Foundation
import Testing

@testable import ReiNeoKit

struct DiscoveryTests {
    let peer = Peer(id: UUID(), name: "RayNeo iO")
    var registered: Registration {
        Registration(id: peer.id, name: peer.name, address: Data(count: 6), client: Data(count: 6), confirmed: true)
    }

    @Test func dismissingThePickerRestoresThePendingBackgroundConnection() async throws {
        let runtime = GlassesRuntime()
        try await runtime.restorePairing(registration: registered, client: registered.client)
        await runtime.handle(.waiting(peer.id))
        await runtime.findGlasses()
        await runtime.stopSearching()
        #expect(await runtime.state.connection == .connecting(peer.name))
        await runtime.handle(.waiting(peer.id))
        #expect(await runtime.state.connection == .waiting(peer.name))
    }

    @Test func aCompletedSearchKeepsResultsOnlyUntilTheUserDismissesThePicker() async {
        let runtime = GlassesRuntime()
        await runtime.findGlasses()
        await runtime.handle(.found(peer))
        await runtime.handle(.found(peer))
        await runtime.handle(.scanEnded)
        #expect(await runtime.state.nearby == [peer])
        await runtime.stopSearching()
        #expect(await runtime.state.nearby.isEmpty)
        await runtime.pair(peer)
        #expect(await runtime.state.connection == .unpaired)
    }

    @Test func reopeningSearchDuringAnAutomaticRetryStillResumesItAfterTimeout() async throws {
        let runtime = GlassesRuntime()
        try await runtime.restorePairing(registration: registered, client: registered.client)
        await runtime.handle(.failed(peer, "Out of range"))
        await runtime.findGlasses()
        await runtime.handle(.scanEnded)
        await runtime.findGlasses()
        await runtime.handle(.scanEnded)
        await runtime.stopSearching()
        #expect(await runtime.state.connection == .connecting(peer.name))
    }

    @Test func lateEventsFromTheCancelledAttemptCannotChooseWhileBrowsing() async throws {
        let runtime = GlassesRuntime()
        try await runtime.restorePairing(registration: registered, client: registered.client)
        await runtime.findGlasses()
        await runtime.handle(.opened(UUID(), peer))
        await runtime.handle(.failed(peer, "Old failure"))
        await runtime.handle(.found(peer))
        #expect(await runtime.state.nearby == [peer])
        #expect(await runtime.state.retryAt == nil)
        await runtime.pair(peer)
        await runtime.stopSearching()
        #expect(await runtime.state.connection == .connecting(peer.name))
        await runtime.handle(.opened(UUID(), peer))
        #expect(await runtime.state.connection == .authenticating(peer.name))
    }

    @Test func standaloneClientDoesNotRestrictNewSelections() async throws {
        let runtime = GlassesRuntime(voice: SpeechService().client, deleteRegistration: {})
        try await runtime.restorePairing(registration: nil, client: registered.client)
        await runtime.reconnect()
        #expect(await runtime.state.discovery == .idle)
        await runtime.findGlasses()
        let other = Peer(id: UUID(), name: peer.name)
        await runtime.handle(.found(other))
        #expect(await runtime.state.nearby == [other])
        await runtime.handle(.found(peer))
        await runtime.handle(.scanEnded)
        #expect(await runtime.state.discovery == .finished)
        #expect(await runtime.state.nearby.contains(peer))
        await runtime.pair(peer)
        #expect(await runtime.state.discovery == .idle)
        #expect(await runtime.state.connection == .connecting(peer.name))
        await runtime.handle(.failed(peer, "Offline"))
        #expect(await runtime.state.retryAt == nil)
    }

    @Test func closingSearchAfterAnOwnershipMismatchDoesNotTryToRebind() async throws {
        let runtime = GlassesRuntime()
        try await runtime.restorePairing(registration: registered, client: registered.client)
        let id = UUID()
        await runtime.handle(.opened(id, peer))
        await runtime.handle(.input(id, .status(registered.address + [2] + Data(repeating: 1, count: 6))))
        #expect(await runtime.state.issue == PairingError.differentOwner.localizedDescription)
        await runtime.findGlasses()
        await runtime.stopSearching()
        #expect(await runtime.state.connection == .disconnected(peer.name))
        #expect(await runtime.state.retryAt == nil)
    }
}

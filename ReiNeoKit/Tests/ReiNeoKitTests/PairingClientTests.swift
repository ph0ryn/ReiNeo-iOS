import Foundation
import Testing

@testable import ReiNeoKit

struct PairingClientTests {
    private let fixture = DeviceSessionTests()

    private func select(_ g: ConnectedGlasses, status: Data) async {
        await g.runtime.findGlasses()
        await g.runtime.handle(.found(g.peer))
        await g.runtime.pair(g.peer)
        await g.runtime.handle(.opened(g.id, g.peer))
        await g.input(.status(status))
    }

    @Test(arguments: [UInt8(0), 0x12])
    func cancelledSetupKeepsTheClientButDoesNotReconnectUntilSelected(flags: UInt8) async throws {
        let (clients, writes) = AsyncStream<Data>.makeStream()
        let runtime = GlassesRuntime(voice: SpeechService().client,
            savePairingClient: { writes.yield($0) },
            saveRegistration: { _ in Issue.record("Saved an unfinished registration") })
        let initial = ConnectedGlasses(runtime: runtime)
        let pairing = fixture.address + [flags] + Data(repeating: flags == 0 ? 0 : 9, count: 6)
        await select(initial, status: pairing)
        let client = try #require(await runtime.pendingClient)
        await initial.input(.subscribed)
        #expect(try await initial.frames(on: 16).count == 1)
        await runtime.handle(.closed(initial.id, "Interrupted"))
        #expect(await runtime.registeredPeer == nil)
        await runtime.reconnect()
        #expect(await runtime.state.connection == .unpaired)

        let retry = ConnectedGlasses(runtime: runtime, peer: initial.peer)
        await select(retry, status: pairing)
        #expect(await runtime.pendingClient == client)
        #expect(await runtime.registeredPeer == nil)
        writes.finish()
        #expect(await clients.reduce(into: []) { $0.append($1) } == [client])
    }

    @Test func confirmedClientSurvivesUnlinkAndIsReusedForNewGlasses() async throws {
        let suite = "ReiNeoTests.Pairing." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let (clients, writes) = AsyncStream<Data>.makeStream()
        let runtime = GlassesRuntime(voice: SpeechService().client,
            defaults: try #require(UserDefaults(suiteName: suite)),
            savePairingClient: { writes.yield($0) }, deleteRegistration: {})
        let g = ConnectedGlasses(runtime: runtime)
        let saved = Registration(id: g.peer.id, name: g.peer.name, address: fixture.address,
            client: fixture.client, confirmed: true)
        try await runtime.restorePairing(registration: saved, client: saved.client)
        #expect(await runtime.state.connection == .connecting(g.peer.name))
        await runtime.handle(.opened(g.id, g.peer))
        try await g.authenticate()
        await runtime.setForeground(true)
        let target = try #require(await runtime.state.unlinkTarget)
        let task = Task { await runtime.unlink(target) { _ in Issue.record("Unexpected iOS removal") } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await !runtime.state.unlinking, ContinuousClock.now < deadline { await Task.yield() }
        try #require(await runtime.state.unlinking)
        try await g.receive(16, TLV(0x15, []).encoded)
        await task.value
        try #require(await runtime.registeredPeer == nil)

        let next = ConnectedGlasses(runtime: runtime)
        await select(next, status: Data(count: 13))
        #expect(await runtime.pendingClient == saved.client)
        writes.finish()
        #expect(await clients.reduce(into: []) { $0.append($1) } == [])
    }

    @Test(arguments: [true, false])
    func unreadablePairingBlocksDiscoveryAndAccessorySetup(clientUnavailable: Bool) async throws {
        let runtime = GlassesRuntime(voice: SpeechService().client,
            savePairingClient: { _ in Issue.record("Overwrote an inaccessible client") },
            saveRegistration: { _ in Issue.record("Overwrote an inaccessible registration") },
            deleteRegistration: { Issue.record("Deleted an inaccessible registration") })
        await runtime.loadPairing(allowMigration: false, readClient: {
            if clientUnavailable { throw Keychain.Failure(status: -1) }
            return fixture.client
        }, readRegistration: {
            if !clientUnavailable { throw CocoaError(.fileReadUnknown) }
            return nil
        })
        let issue = try #require(await runtime.state.issue)
        await runtime.dismissIssue()
        await runtime.findGlasses()
        #expect(await runtime.state.discovery == .idle)
        #expect(await runtime.state.issue == issue)
        await #expect(throws: SetupFailure(message: issue, requiresExplanation: true)) {
            try await runtime.setUpAccessory(id: UUID(), name: "RayNeo") { _ in
                Issue.record("Authorized an inaccessible registration")
            }
        }
    }

    enum StoredRegistration: CaseIterable { case missing, malformed, legacy }

    @Test(arguments: [true, false], StoredRegistration.allCases)
    func restoringOnlyTheClientRequiresSelectionProofAndApproval(
        approved: Bool, stored: StoredRegistration
    ) async throws {
        let suite = "ReiNeoTests.Pairing." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let (records, writes) = AsyncStream<Registration>.makeStream()
        let runtime = GlassesRuntime(voice: SpeechService().client,
            defaults: try #require(UserDefaults(suiteName: suite)),
            savePairingClient: { _ in Issue.record("Replaced an existing identifier") },
            saveRegistration: { writes.yield($0) },
            deleteRegistration: { Issue.record("Deleted registration during recovery") })
        let g = ConnectedGlasses(runtime: runtime)
        await runtime.loadPairing(allowMigration: true, readClient: { fixture.client }, readRegistration: {
            switch stored {
            case .missing: return nil
            case .malformed: return PairingTests().record(confirmed: false)
            case .legacy: return try JSONDecoder().decode(Registration.self, from: Data("{}".utf8))
            }
        })
        #expect(await runtime.registeredPeer == nil)
        #expect(await runtime.state.connection == .unpaired)
        if stored != .missing {
            #expect(await runtime.state.issue?.contains("Find Nearby Glasses") == true)
            await runtime.findGlasses()
            try #require(await runtime.state.discovery == .scanning)
            await runtime.stopSearching()
        }
        await runtime.reconnect()
        await runtime.handle(.opened(UUID(), g.peer))
        #expect(await runtime.state.connection == .unpaired)
        let setup = Task {
            try await runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) { address in
                #expect(address == fixture.address)
                #expect(await runtime.registeredPeer == nil)
                #expect(await !runtime.state.connection.ready)
                if !approved { throw CancellationError() }
            }
        }
        defer { setup.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await runtime.state.connection == .unpaired, ContinuousClock.now < deadline { await Task.yield() }
        try #require(await runtime.state.connection == .connecting(g.peer.name))
        await runtime.handle(.opened(g.id, g.peer))
        try await g.proveRegistration()
        if approved {
            try await setup.value
            #expect(await runtime.state.systemSetup == .managed)
            #expect(await runtime.state.connection.ready)
        } else {
            await #expect(throws: CancellationError.self) { try await setup.value }
            #expect(await runtime.registeredPeer == nil)
            #expect(await runtime.state.connection == .unpaired)
        }
        writes.finish()
        let saved = Registration(id: g.peer.id, name: g.peer.name, address: fixture.address,
            client: fixture.client, confirmed: true)
        #expect(await records.reduce(into: []) { $0.append($1) } == (approved ? [saved] : []))
        let first = try #require(try await g.frames(on: 16).first)
        let hello = try #require(try TLV.parse(first.payload).first)
        #expect(try TLV.parse(hello.value).contains(TLV(0x1b, [2])))
    }

    @Test func storageFailureStopsPairingBeforeTheClientIsSent() async throws {
        let error = Keychain.Failure(status: -1)
        let runtime = GlassesRuntime(voice: SpeechService().client,
            savePairingClient: { _ in throw error })
        let g = ConnectedGlasses(runtime: runtime)
        await select(g, status: Data(count: 13))
        await g.input(.subscribed)
        #expect(await runtime.state.issue == error.localizedDescription)
        #expect(await runtime.state.connection == .unpaired)
        #expect(try await g.frames(on: 16).isEmpty)
    }

    @Test func missingClientAndUnconfirmedOrMalformedRecordsFailWithoutMutatingStorage() async {
        let runtime = GlassesRuntime(voice: SpeechService().client,
            savePairingClient: { _ in Issue.record("Backfilled client") },
            deleteRegistration: { Issue.record("Deleted registration") })
        let saved = PairingTests().record()
        let invalid = Registration(id: saved.id, name: saved.name, address: Data(count: 5),
            client: saved.client, confirmed: true)
        for (record, client) in [(saved, nil), (PairingTests().record(confirmed: false), saved.client),
            (invalid, saved.client)] as [(Registration, Data?)] {
            await #expect(throws: WireError.malformed) {
                try await runtime.restorePairing(registration: record, client: client)
            }
            #expect(await runtime.registeredPeer == nil)
            #expect(await runtime.state.connection == .unpaired)
        }
    }

    @Test func invalidOrConflictingIdentifiersCannotReplaceAnExistingClient() async {
        let runtime = GlassesRuntime(voice: SpeechService().client,
            savePairingClient: { _ in Issue.record("Overwrote a stored identifier") })
        await #expect(throws: WireError.malformed) {
            try await runtime.restorePairing(registration: nil, client: Data(count: 5))
        }
        await #expect(throws: WireError.malformed) {
            try await runtime.restorePairing(registration: PairingTests().record(), client: Data(count: 6))
        }
        #expect(await runtime.registeredPeer == nil)
    }
}

private extension GlassesRuntime {
    var pendingClient: Data? { device?.registration?.client }
}

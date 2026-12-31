import Foundation
import Testing

@testable import ReiNeoKit

struct UnlinkTests {
    let suite = "ReiNeoTests.Unlink." + UUID().uuidString
    let speech = SpeechRuntimeTests()

    private func glasses(delete: @escaping @Sendable () throws -> Void = {}) async throws -> ConnectedGlasses {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let runtime = GlassesRuntime(voice: speech.service.client, defaults: defaults, deleteRegistration: delete)
        await runtime.setForeground(true)
        let g = ConnectedGlasses(runtime: runtime)
        try await g.connect()
        _ = try await g.frames(on: 16)
        return g
    }

    @Test(arguments: [true, false])
    func discardRequiresForegroundAndSuccessfulLocalDeletion(succeeds: Bool) async throws {
        defer { clean() }
        let defaults = try #require(UserDefaults(suiteName: suite))
        let runtime = GlassesRuntime(voice: speech.service.client, defaults: defaults) {
            if !succeeds { throw Keychain.Failure(status: -1) }
        }
        let peer = Peer(id: UUID(), name: "Test")
        await runtime.restore(Registration(id: peer.id, name: peer.name, address: Data(count: 6),
            client: Data(count: 6), confirmed: false))
        await runtime.reconcileSystemAccessories([peer.id])
        await runtime.discardIncompletePairing()
        #expect(await runtime.state.incompletePairing == peer)
        await runtime.setForeground(true)
        let (ids, removed) = AsyncStream<UUID>.makeStream()
        await runtime.discardIncompletePairing { id in
            #expect(await runtime.state.incompletePairing == nil)
            removed.yield(id)
        }
        removed.finish()
        #expect(await ids.reduce(into: []) { $0.append($1) } == (succeeds ? [peer.id] : []))
        #expect(await runtime.state.incompletePairing == (succeeds ? nil : peer))
        #expect(await runtime.state.systemSetup == (succeeds ? .unavailable : .verificationRequired(peer)))
        #expect(await runtime.state.connection == .unpaired)
        #expect(await (runtime.state.issue == nil) == succeeds)
    }

    private func clean() { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private func beginUnlink(_ g: ConnectedGlasses) async throws -> Task<Void, Never> {
        let target = try #require(await g.runtime.state.unlinkTarget)
        try #require(target.connected)
        let task = Task {
            await g.runtime.unlink(target) { _ in Issue.record("Unexpected iOS accessory removal") }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await g.runtime.state.unlinkTarget != nil, ContinuousClock.now < deadline { await Task.yield() }
        try #require(await g.runtime.state.unlinking)
        return task
    }

    @Test(arguments: [TLV(0x15, []), TLV(0x17, [0])])
    func onlyAnUnlinkReplyFromTheVerifiedGlassesConfirmsRemoval(_ reply: TLV) async throws {
        defer { clean() }
        let g = try await glasses()
        let runtime = g.runtime
        await runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(16, reply.encoded)
        #expect(await runtime.state.connection.ready)
        let task = try await beginUnlink(g)
        let requests = try await g.frames(on: 16)
        try #require(requests.count == 1)
        #expect(requests[0].payload == Data([0x14, 0, 0]))
        let ack = try #require(requests[0].acknowledgment)
        await g.input(.bytes(.ble, try ack.encode()))
        try await g.receive(16, TLV(0x17, [2]).encoded)
        try await g.receive(16, reply.encoded, on: .mfi)
        let stale = ConnectedGlasses(runtime: runtime, peer: g.peer)
        try await stale.receive(16, reply.encoded)
        await runtime.reconnect()
        #expect(await runtime.registeredPeer == g.peer.id)
        #expect(await runtime.state.unlinking)

        try await g.receive(16, reply.encoded)
        await task.value
        #expect(await runtime.state.issue == nil)
        #expect(await runtime.state.connection == .unpaired)
        #expect(await runtime.state.accessory == .disconnected)
        #expect(await runtime.state.systemSetup == .unavailable)
        #expect(await !runtime.state.unlinking)
        #expect(await runtime.state.unlinkTarget == nil)
    }

    @Test func unlinkWhileWaitingStopsReconnectionAndAllowsANewPair() async throws {
        defer { clean() }
        let g = try await glasses()
        let runtime = g.runtime
        await runtime.scheduleAccessoryMigration(true)
        try #require(await runtime.state.systemSetup == .scheduled)
        await runtime.handle(.closed(g.id, "Out of range"))
        await runtime.handle(.waiting(g.peer.id))

        let target = try #require(await runtime.state.unlinkTarget)
        #expect(!target.connected)
        await runtime.unlink(target) { _ in Issue.record("Unmanaged glasses have no iOS accessory to remove") }

        #expect(await runtime.state.connection == .unpaired)
        await runtime.handle(.unavailable(.poweredOff))
        #expect(await runtime.state.issue == nil)
        await runtime.handle(.available)
        #expect(await runtime.registeredPeer == nil)
        #expect(await runtime.state.retryAt == nil)
        #expect(await runtime.state.systemSetup == .unavailable)
        #expect(try await g.frames(on: 16).isEmpty)
        await runtime.reconnect()
        await runtime.handle(.opened(UUID(), g.peer))
        #expect(await runtime.state.connection == .unpaired)
        await runtime.findGlasses()
        let other = Peer(id: UUID(), name: g.peer.name)
        await runtime.handle(.found(other))
        #expect(await runtime.state.nearby == [other])
        await runtime.stopSearching()
        try await g.connect()
        #expect(await runtime.state.systemSetup == .available)
    }

    @Test func timeoutCleansUpLocallyWithoutClaimingTheGlassesConfirmed() async throws {
        defer { clean() }
        let g = try await glasses()
        let start = ContinuousClock.now
        let task = try await beginUnlink(g)
        let messages = try await g.messages(on: 21)
        #expect(try messages.contains(NotificationChannel.display(false)))
        await task.value
        #expect(ContinuousClock.now - start >= .seconds(2))
        #expect(await g.runtime.state.connection == .unpaired)
        #expect(await g.runtime.state.issue?.contains("confirm") == true)
    }

    @Test func aLostConnectionCannotReopenDuringUnlink() async throws {
        defer { clean() }
        let g = try await glasses()
        let target = try #require(await g.runtime.state.unlinkTarget)
        let task = try await beginUnlink(g)
        await g.runtime.unlink(target) { _ in Issue.record("Duplicate unlink") }
        #expect(try await g.frames(on: 16).count == 1)
        await g.runtime.handle(.closed(g.id, "Out of range"))
        await task.value
        await g.runtime.handle(.connectionOpportunity(g.peer.id))
        await g.runtime.handle(.available)
        #expect(await g.runtime.state.connection == .unpaired)
        #expect(await g.runtime.state.issue?.contains("confirm") == true)
        await g.runtime.request(.stopScan)
        var canceled: [UUID] = []
        for await command in g.runtime.output {
            if case .stopScan = command { break }
            if case .connect = command { Issue.record("Reconnected while unlinking") }
            if case .cancelSelection(let peer) = command { canceled.append(peer) }
        }
        #expect(canceled == [g.peer.id])
    }

    @Test func waitingForTheUnlinkReplyDoesNotAllowMoreFeatureRequests() async throws {
        defer { clean() }
        let g = try await glasses()
        let task = try await beginUnlink(g)
        #expect(await !g.runtime.state.connection.ready)
        #expect(await !g.runtime.state.canFindAccessory)
        await g.runtime.refresh()
        try await g.receive(15, GlassesSettingsTests().status.encoded)
        #expect(await g.runtime.state.info.battery == nil)
        #expect(try await g.frames(on: 15).isEmpty)
        try await g.receive(16, TLV(0x17, [0]).encoded)
        await task.value
        #expect(await g.runtime.state.connection == .unpaired)
    }

    @Test func staleOnlineConfirmationCannotBecomeAnOfflineRemoval() async throws {
        defer { clean() }
        let g = try await glasses { Issue.record("Deleted a registration after the connection changed") }
        let target = try #require(await g.runtime.state.unlinkTarget)
        await g.runtime.handle(.closed(g.id, "Out of range"))
        await g.runtime.unlink(target) { _ in Issue.record("Unexpected iOS accessory removal") }
        #expect(await g.runtime.registeredPeer == g.peer.id)
        #expect(await g.runtime.state.issue != nil)
        #expect(try await g.frames(on: 16).isEmpty)
    }

    @Test(arguments: [true, false])
    func onlyTheLinkedAccessoryIsRemovedAndDenialLeavesManualInstructions(allowed: Bool) async throws {
        defer { clean() }
        let g = try await glasses()
        let runtime = g.runtime
        await runtime.confirmSystemAccessory(g.peer.id)
        await runtime.reconcileSystemAccessories([g.peer.id, UUID()], withClassicIdentifier: [g.peer.id])
        await runtime.handle(.closed(g.id, "Offline"))
        let target = try #require(await runtime.state.unlinkTarget)
        let (ids, removed) = AsyncStream<UUID>.makeStream()
        await runtime.unlink(target) { id in
            removed.yield(id)
            await runtime.systemAccessoryRemoved(id)
            await runtime.findGlasses()
            #expect(await runtime.state.discovery == .idle)
            if !allowed { throw CancellationError() }
        }
        removed.finish()
        #expect(await ids.reduce(into: []) { $0.append($1) } == [g.peer.id])
        #expect(await runtime.state.connection == .unpaired)
        #expect(await runtime.state.systemSetup == .unavailable)
        #expect(await runtime.state.hasClassicIdentifier == nil)
        if allowed {
            #expect(await runtime.state.issue == nil)
        } else {
            #expect(await runtime.state.issue?.contains("Bluetooth") == true)
        }
        try await g.connect()
        #expect(await runtime.state.systemSetup == .available)
    }

    @Test func failedLocalRemovalKeepsTheSavedPairAndItsIOSAccessForRetry() async throws {
        defer { clean() }
        let g = try await glasses { throw Keychain.Failure(status: -1) }
        let runtime = g.runtime
        await runtime.confirmSystemAccessory(g.peer.id)
        await runtime.handle(.unavailable(.poweredOff))
        let target = try #require(await runtime.state.unlinkTarget)
        await runtime.unlink(target) { _ in Issue.record("Removed access despite a Keychain failure") }
        #expect(await runtime.state.issue?.contains("Keychain") == true)
        #expect(await runtime.state.unlinkTarget == target)
        #expect(await runtime.state.systemSetup == .managed)
        #expect(await runtime.registeredPeer == g.peer.id)
    }

    @Test func removingARevokedPairClearsTheReauthorizationRequirement() async throws {
        defer { clean() }
        let g = try await glasses()
        await g.runtime.confirmSystemAccessory(g.peer.id)
        await g.runtime.systemAccessoryRemoved(g.peer.id)
        try #require(await g.runtime.state.systemSetup == .authorizationRequired)
        let target = try #require(await g.runtime.state.unlinkTarget)
        await g.runtime.unlink(target) { _ in Issue.record("iOS already removed this accessory") }
        #expect(await g.runtime.state.issue == nil)
        try await g.connect()
        #expect(await g.runtime.state.systemSetup == .available)
    }

    @Test func unlinkingStopsLocationUpdatesWhileWaitingForTheGlasses() async throws {
        defer { clean() }
        let g = try await glasses()
        let navigation = NavigationRuntimeTests()
        try await g.receive(6, CapabilityPacket.response("OK", ["small.navigation.main": "1.0.0.2"]).encoded())
        let id = try await navigation.begin(g)
        _ = try await navigation.guide(g, id)
        await g.runtime.handle(.closed(g.id, "Out of range"))
        try #require(await g.runtime.state.navigation.phase == .reconnecting)
        let target = try #require(await g.runtime.state.unlinkTarget)
        await g.runtime.unlink(target) { _ in Issue.record("Unexpected iOS accessory removal") }
        #expect(await g.runtime.state.navigation.phase == .idle)
        #expect(await navigation.requestedLocation(g, id: id, start: false))
    }

    @Test func unlinkEndsConversationRecoveryButKeepsTheAccount() async throws {
        defer { clean() }
        let g = try await glasses()
        await g.runtime.configureSpeechFixture(history: speech.folder)
        let account = await g.runtime.state.account
        try await g.receive(15, speech.settings.encoded)
        try await g.receive(6, CapabilityPacket.response("OK", ["small.conversationassist.main": "1.0.0.1"]).encoded())
        try await g.receive(23, Message(type: 1, text: #"{"sid":"chat","trigger":2,"code":0}"#).encoded)
        let call = try await speech.service.call(0)
        await call.emit(.ready)
        await g.runtime.handle(.closed(g.id, "Out of range"))
        try #require(await g.runtime.state.answers.phase == .checkingSession)
        let target = try #require(await g.runtime.state.unlinkTarget)
        await g.runtime.unlink(target) { _ in Issue.record("Unexpected iOS accessory removal") }
        #expect(await g.runtime.state.answers.phase == .idle)
        #expect(await g.runtime.state.account == account)
    }
}

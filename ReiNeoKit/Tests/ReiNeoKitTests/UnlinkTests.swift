import Foundation
import Testing

@testable import ReiNeoKit

struct UnlinkTests {
    let suite = "ReiNeoTests.Unlink." + UUID().uuidString
    let speech = SpeechRuntimeTests()

    private func glasses(delete: @escaping @Sendable () throws -> Void = {}) async throws -> ConnectedGlasses {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let runtime = GlassesRuntime(
            voice: speech.service.client, defaults: defaults, calendarSource: TestCalendars(), deleteRegistration: delete)
        await runtime.setForeground(true)
        let g = ConnectedGlasses(runtime: runtime)
        try await g.connect()
        _ = try await g.frames(on: 16)
        return g
    }

    @Test func unconfirmedRegistrationCannotBeUnlinkedOrDeletedDuringRestore() async throws {
        let runtime = GlassesRuntime(voice: speech.service.client,
            deleteRegistration: { Issue.record("Unexpected registration deletion") })
        let record = PairingTests().record(confirmed: false)
        await #expect(throws: WireError.malformed) {
            try await runtime.restorePairing(registration: record, client: record.client)
        }
        #expect(await runtime.state.unlinkTarget == nil)
        #expect(await runtime.state.connection == .unpaired)
    }

    private func clean() { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private func beginUnlink(
        _ g: ConnectedGlasses,
        removeAccessory: @escaping @MainActor @Sendable (UUID) async throws -> Void = { _ in
            Issue.record("Unexpected iOS accessory removal")
        }
    ) async throws -> Task<Void, Never> {
        let target = try #require(await g.runtime.state.unlinkTarget)
        try #require(target.connection == g.id)
        let task = Task {
            await g.runtime.unlink(target, removeAccessory: removeAccessory)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await g.runtime.state.unlinkTarget != nil, ContinuousClock.now < deadline { await Task.yield() }
        try #require(await g.runtime.state.unlinking)
        return task
    }

    private func confirmUnlink(_ g: ConnectedGlasses) async throws {
        let task = try await beginUnlink(g)
        try await g.receive(16, TLV(0x15, []).encoded)
        await task.value
    }

    private func reconnect(_ g: ConnectedGlasses) async throws -> ConnectedGlasses {
        let next = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        await g.runtime.reconnect()
        try #require(await g.runtime.state.connection == .connecting(g.peer.name))
        await g.runtime.handle(.opened(next.id, next.peer))
        try await next.authenticate()
        return next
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

    @Test func waitingRequiresReconnectionBeforeUnlinkAndConfirmedRemovalAllowsANewPair() async throws {
        defer { clean() }
        let g = try await glasses()
        let runtime = g.runtime
        await runtime.scheduleAccessoryMigration(true)
        try #require(await runtime.state.systemSetup == .scheduled)
        await runtime.handle(.closed(g.id, "Out of range"))
        await runtime.handle(.waiting(g.peer.id))

        #expect(await runtime.state.connection == .waiting(g.peer.name))
        #expect(await runtime.state.canReconnect)
        #expect(await runtime.state.unlinkTarget == nil)
        let next = try await reconnect(g)
        try await confirmUnlink(next)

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
        await runtime.pair(other)
        #expect(await runtime.state.connection == .connecting(other.name))
        #expect(await runtime.registeredPeer == nil)
    }

    @Test func unlinkClearsTheNotificationDisplaySettings() async throws {
        defer { clean() }
        let g = try await glasses()
        await g.runtime.requestNotificationDisplay(true)
        await g.runtime.setNotificationFixedDuration(.ten)
        await g.runtime.setNotificationDisplayMode(.dynamic)
        try #require(await g.runtime.state.notificationDisplayEnabled)
        try await confirmUnlink(g)
        #expect(await !g.runtime.state.notificationDisplayEnabled)
        #expect(await g.runtime.state.notificationDisplayMode == .fixed)
        #expect(await g.runtime.state.notificationFixedDuration == .five)
        let defaults = try #require(UserDefaults(suiteName: suite))
        #expect(defaults.object(forKey: GlassesRuntime.notificationDisplayModeKey) == nil)
        #expect(defaults.object(forKey: GlassesRuntime.notificationFixedDurationKey) == nil)
        let next = try await glasses()
        #expect(await !next.runtime.state.notificationDisplayEnabled)
    }

    @Test func pairingTheSameGlassesAfterUnlinkingDoesNotRestoreCalendarSync() async throws {
        defer { clean() }
        let g = try await glasses()
        let settings = CalendarSyncSettings(calendarIDs: ["work"])
        await g.runtime.setCalendarSync(settings)
        await g.runtime.waitForCalendar()
        try #require(await g.runtime.state.schedule.settings == settings)
        try await confirmUnlink(g)
        #expect(await g.runtime.state.schedule.settings == nil)

        let next = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        try await next.connect()
        await next.runtime.waitForCalendar()
        #expect(await next.runtime.state.schedule.settings == nil)
        #expect(try await next.frames(on: 22).isEmpty)
    }

    @Test func unlinkClearsTheLastReportedLifeLogSwitch() async throws {
        defer { clean() }
        let g = try await glasses()
        try await g.receive(15, Message.command(21, "life_log_switch", value: 1).encoded)
        try #require(await g.runtime.state.lifeLogSwitchOn)
        try await confirmUnlink(g)
        #expect(await !g.runtime.state.lifeLogSwitchOn)
        let next = try await glasses()
        #expect(await !next.runtime.state.lifeLogSwitchOn)
    }

    @Test func timeoutKeepsRegistrationAndRejectsLateRepliesOnTheNextAttempt() async throws {
        defer { clean() }
        let g = try await glasses { Issue.record("Deleted the registration without confirmation") }
        await g.runtime.requestNotificationDisplay(true)
        await g.runtime.setNotificationFixedDuration(.eight)
        await g.runtime.setNotificationDisplayMode(.dynamic)
        try await g.receive(15, Message.command(21, "life_log_switch", value: 1).encoded)
        await g.runtime.confirmSystemAccessory(g.peer.id)
        let start = ContinuousClock.now
        let task = try await beginUnlink(g)
        let messages = try await g.messages(on: 21)
        #expect(try messages.contains(NotificationChannel.display(false)))
        await task.value
        #expect(ContinuousClock.now - start >= .seconds(2))
        #expect(await g.runtime.state.connection == .disconnected(g.peer.name))
        #expect(await g.runtime.state.notificationDisplayEnabled)
        #expect(await g.runtime.state.notificationDisplayMode == .dynamic)
        #expect(await g.runtime.state.notificationFixedDuration == .eight)
        let defaults = try #require(UserDefaults(suiteName: suite))
        #expect(defaults.integer(forKey: GlassesRuntime.notificationDisplayModeKey) == 1)
        #expect(defaults.integer(forKey: GlassesRuntime.notificationFixedDurationKey) == 8)
        #expect(await g.runtime.state.lifeLogSwitchOn)
        #expect(await g.runtime.state.canReconnect)
        #expect(await g.runtime.state.issue?.contains("confirm") == true)
        #expect(await g.runtime.state.systemSetup == .managed)
        try #require(await g.runtime.registeredPeer == g.peer.id)
        let next = try await reconnect(g)
        let retry = try await beginUnlink(next)
        try await g.receive(16, TLV(0x15, []).encoded)
        #expect(await g.runtime.state.unlinking)
        await g.runtime.handle(.closed(next.id, "Out of range"))
        await retry.value
        #expect(await g.runtime.registeredPeer == g.peer.id)
    }

    @Test func findingGlassesStillPairedAfterOfflineRemovalExplainsHowToRecover() async throws {
        let retry = ConnectedGlasses()
        let runtime = retry.runtime
        let setup = Task {
            try await runtime.setUpAccessory(id: retry.peer.id, name: retry.peer.name) { _ in
                Issue.record("Approved a registration the phone no longer has")
            }
        }
        defer { setup.cancel() }
        var output = runtime.output.makeAsyncIterator()
        guard case .connect(retry.peer, false) = await output.next() else {
            Issue.record("Missing initial connection request")
            return
        }
        await runtime.handle(.opened(retry.id, retry.peer))
        let fixture = PairingTests()
        await retry.input(.status(fixture.address + [2] + fixture.client))
        do {
            try await setup.value
            Issue.record("Reused the old registration")
        } catch let error as SetupFailure {
            #expect(error.requiresExplanation)
            #expect(error.message.contains("Unlink"))
            #expect(error.message.contains("RayNeo support"))
            #expect(!error.message.contains("another device"))
        }
        #expect(await runtime.state.connection == .unpaired)
        #expect(await runtime.registeredPeer == nil)
        #expect(try await retry.frames(on: 16).isEmpty)
    }

    @Test func aLostConnectionCannotReopenDuringUnlink() async throws {
        defer { clean() }
        let g = try await glasses { Issue.record("Deleted a registration after a disconnection") }
        let target = try #require(await g.runtime.state.unlinkTarget)
        let task = try await beginUnlink(g)
        await g.runtime.unlink(target) { _ in Issue.record("Duplicate unlink") }
        #expect(try await g.frames(on: 16).count == 1)
        await g.runtime.handle(.closed(g.id, "Out of range"))
        await task.value
        await g.runtime.handle(.connectionOpportunity(g.peer.id))
        await g.runtime.handle(.available)
        #expect(await g.runtime.state.connection == .disconnected(g.peer.name))
        #expect(await g.runtime.state.issue?.contains("confirm") == true)
        #expect(await g.runtime.state.unlinkTarget == nil)
        #expect(await g.runtime.registeredPeer == g.peer.id)
        await g.runtime.request(.stopScan)
        var canceled: [UUID] = []
        for await command in g.runtime.output {
            if case .stopScan = command { break }
            if case .connect = command { Issue.record("Reconnected while unlinking") }
            if case .cancelSelection(let peer) = command { canceled.append(peer) }
        }
        #expect(canceled == [g.peer.id])
        let next = try await reconnect(g)
        await g.runtime.unlink(target) { _ in Issue.record("Accepted a stale confirmation") }
        #expect(await g.runtime.state.connection.ready)
        #expect(await g.runtime.state.unlinkTarget?.connection == next.id)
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
        let (ids, removed) = AsyncStream<UUID>.makeStream()
        let task = try await beginUnlink(g) { id in
            removed.yield(id)
            await runtime.systemAccessoryRemoved(id)
            await runtime.findGlasses()
            #expect(await runtime.state.discovery == .idle)
            if !allowed { throw CancellationError() }
        }
        try await g.receive(16, TLV(0x15, []).encoded)
        await runtime.handle(.closed(g.id, "Unlinked"))
        await task.value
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
        #expect(await runtime.registeredPeer == nil)
        #expect(await !runtime.state.canReconnect)
    }

    @Test func failedLocalRemovalKeepsTheSavedPairAndItsIOSAccessForRetry() async throws {
        defer { clean() }
        let g = try await glasses { throw Keychain.Failure(status: -1) }
        let runtime = g.runtime
        await runtime.requestNotificationDisplay(true)
        await runtime.setNotificationFixedDuration(.ten)
        await runtime.setNotificationDisplayMode(.dynamic)
        try await g.receive(15, Message.command(21, "life_log_switch", value: 1).encoded)
        await runtime.confirmSystemAccessory(g.peer.id)
        try await confirmUnlink(g)
        #expect(await runtime.state.notificationDisplayEnabled)
        #expect(await runtime.state.notificationDisplayMode == .dynamic)
        #expect(await runtime.state.notificationFixedDuration == .ten)
        let defaults = try #require(UserDefaults(suiteName: suite))
        #expect(defaults.integer(forKey: GlassesRuntime.notificationDisplayModeKey) == 1)
        #expect(defaults.integer(forKey: GlassesRuntime.notificationFixedDurationKey) == 10)
        #expect(await runtime.state.lifeLogSwitchOn)
        #expect(await runtime.state.issue?.contains("Keychain") == true)
        #expect(await runtime.state.unlinkTarget == nil)
        #expect(await runtime.state.systemSetup == .managed)
        #expect(await runtime.registeredPeer == g.peer.id)
    }

    @Test func revokedAccessAndFinishSetupKeepTheSavedRegistration() async throws {
        defer { clean() }
        let g = try await glasses { Issue.record("Deleted a registration while setup was pending") }
        let runtime = g.runtime
        await runtime.confirmSystemAccessory(g.peer.id)
        let stale = try #require(await runtime.state.unlinkTarget)
        await runtime.systemAccessoryRemoved(g.peer.id)
        try #require(await runtime.state.systemSetup == .authorizationRequired)
        #expect(await runtime.state.unlinkTarget == nil)
        await runtime.reconcileSystemAccessories([g.peer.id])
        try #require(await runtime.state.systemSetup == .verificationRequired(g.peer))
        #expect(await runtime.state.unlinkTarget == nil)
        #expect(await !runtime.state.canReconnect)
        await runtime.unlink(stale) { _ in Issue.record("Removed an accessory awaiting verification") }
        #expect(await runtime.registeredPeer == g.peer.id)
        #expect(await runtime.state.systemSetup == .verificationRequired(g.peer))
    }

    @Test func unlinkAfterReconnectionStopsLocationUpdates() async throws {
        defer { clean() }
        let g = try await glasses()
        let navigation = NavigationRuntimeTests()
        try await g.receive(6, CapabilityPacket.response("OK", ["small.navigation.main": "1.0.0.2"]).encoded())
        let id = try await navigation.begin(g)
        _ = try await navigation.guide(g, id)
        await g.runtime.handle(.closed(g.id, "Out of range"))
        try #require(await g.runtime.state.navigation.phase == .reconnecting)
        #expect(await g.runtime.state.unlinkTarget == nil)
        let next = try await reconnect(g)
        try await confirmUnlink(next)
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
        #expect(await g.runtime.state.unlinkTarget == nil)
        let next = try await reconnect(g)
        try await confirmUnlink(next)
        #expect(await g.runtime.state.answers.phase == .idle)
        #expect(await g.runtime.state.account == account)
    }
}

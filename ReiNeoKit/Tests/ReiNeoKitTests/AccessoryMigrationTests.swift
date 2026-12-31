import Foundation
import Testing

@testable import ReiNeoKit

struct AccessoryMigrationTests {
    let suite = "ReiNeoTests.Accessory." + UUID().uuidString
    let peer = Peer(id: UUID(), name: "Test Glasses")
    var record: Registration {
        .init(
            id: peer.id, name: peer.name, address: Data(repeating: 3, count: 6),
            client: Data(repeating: 6, count: 6), confirmed: true)
    }

    func runtime() throws -> GlassesRuntime {
        let defaults = try #require(UserDefaults(suiteName: suite))
        return GlassesRuntime(voice: SpeechService().client, defaults: defaults, deleteRegistration: {})
    }
    func clean() { UserDefaults.standard.removePersistentDomain(forName: suite) }

    func request() async throws {
        let current = try runtime()
        try await current.restorePairing(registration: record, client: record.client)
        await current.setForeground(true)
        await current.scheduleAccessoryMigration(true)
        #expect(await current.state.systemSetup == .scheduled)
    }

    func connections(_ runtime: GlassesRuntime) async -> [Peer] {
        await runtime.request(.stopScan)
        var attempts: [Peer] = []
        for await item in runtime.output {
            if case .stopScan = item { break }
            if case .connect(let peer, let reconnect) = item {
                #expect(reconnect)
                attempts.append(peer)
            }
            if case .scan = item { Issue.record("Unexpected Bluetooth scan") }
        }
        return attempts
    }

    @Test func permissionRevocationStopsBothLinksAndBlocksUnsolicitedReconnection() async throws {
        defer { clean() }
        let current = try runtime()
        let g = ConnectedGlasses(runtime: current, peer: peer)
        try await g.connect()
        await current.confirmSystemAccessory(peer.id)
        await current.handle(.accessory(g.id, .connected("Protocol")))
        await current.systemAccessoryRemoved(UUID())
        #expect(await current.state.connection.ready)
        _ = await connections(current)
        await current.systemAccessoryRemoved(peer.id)
        #expect(await current.state.connection == .disconnected(peer.name))
        #expect(await current.state.accessory == .disconnected)
        #expect(await current.registeredPeer == peer.id)
        await current.handle(.opened(UUID(), peer))
        await current.handle(.failed(peer, "Old event"))
        #expect(await current.state.connection == .disconnected(peer.name))
        #expect(await current.state.retryAt == nil)
        await current.reconnect()
        #expect(await connections(current).isEmpty)
        let next = try runtime()
        try await next.restorePairing(registration: record, client: record.client)
        #expect(await next.state.connection == .disconnected(peer.name))
        #expect(await connections(next).isEmpty)
    }

    @Test func aSuccessfulAuthorizationCanPrecedeTheUpdatedAccessoryList() async throws {
        defer { clean() }
        let current = try runtime()
        let g = ConnectedGlasses(runtime: current, peer: peer)
        try await g.connect()
        await current.confirmSystemAccessory(peer.id)

        await current.reconcileSystemAccessories([], finishingAuthorizationFor: peer.id)
        #expect(await current.state.connection.ready)
        #expect(await current.state.systemSetup == .managed)
        #expect(await current.state.issue == nil)
        #expect(await current.state.hasClassicIdentifier == nil)

        await current.reconcileSystemAccessories([peer.id], withClassicIdentifier: [peer.id])
        #expect(await current.state.hasClassicIdentifier == true)
        #expect(await current.state.connection.ready)
        let next = try runtime()
        try await next.restorePairing(registration: record, client: record.client)
        #expect(await next.state.systemSetup == .managed)
    }

    enum Revocation: CaseIterable { case removed, missing, otherPair }

    @Test(arguments: Revocation.allCases)
    func aFinishingPickerDoesNotMaskRevocation(_ event: Revocation) async throws {
        defer { clean() }
        let current = try runtime()
        let g = ConnectedGlasses(runtime: current, peer: peer)
        try await g.connect()
        await current.confirmSystemAccessory(peer.id)
        await current.reconcileSystemAccessories([], finishingAuthorizationFor: peer.id)
        switch event {
        case .removed: await current.systemAccessoryRemoved(peer.id)
        case .missing: await current.reconcileSystemAccessories([])
        case .otherPair: await current.reconcileSystemAccessories([], finishingAuthorizationFor: UUID())
        }
        #expect(await current.state.systemSetup == .authorizationRequired)
        #expect(await current.state.connection == .disconnected(peer.name))
        #expect(await current.registeredPeer == peer.id)
    }

    @Test func aClassicIdentifierBelongsOnlyToTheAuthorizedPairAndDoesNotProveAnMFiLink() async throws {
        defer { clean() }
        let current = try runtime()
        let g = ConnectedGlasses(runtime: current, peer: peer)
        try await g.connect()
        let other = UUID()
        await current.confirmSystemAccessory(peer.id)
        #expect(await current.state.hasClassicIdentifier == nil)
        await current.reconcileSystemAccessories([peer.id, other], withClassicIdentifier: [other])
        #expect(await current.state.hasClassicIdentifier == false)
        await current.handle(.accessory(g.id, .notFound))
        #expect(await current.state.accessory.canPair)
        await current.reconcileSystemAccessories([peer.id], withClassicIdentifier: [peer.id])
        #expect(await current.state.hasClassicIdentifier == true)
        #expect(await current.state.accessory == .notFound)
        #expect(await !current.state.mfiVerified)
        #expect(await current.state.connection.ready)
        await current.systemAccessoryRemoved(peer.id)
        #expect(await current.state.hasClassicIdentifier == nil)
        #expect(await current.state.systemSetup == .authorizationRequired)
    }

    @Test func migrationWaitsForThePickerBeforeBluetoothAndUsesTheConfirmedPeripheralOnly() async throws {
        defer { clean() }
        try await request()
        let launch = try runtime()
        try await launch.restorePairing(registration: record, client: record.client, allowMigration: true)
        #expect(await launch.state.systemSetup == .presenting(peer))
        await launch.findGlasses()
        await launch.reconnect()
        await launch.completeAccessoryMigration(id: UUID(), authorized: true)
        #expect(await connections(launch).isEmpty)
        await launch.completeAccessoryMigration(id: peer.id, authorized: true)
        await launch.completeAccessoryMigration(id: peer.id, authorized: true)
        #expect(await connections(launch) == [peer])
        #expect(await launch.state.systemSetup == .managed)
        let next = try runtime()
        try await next.restorePairing(registration: record, client: record.client, allowMigration: true)
        #expect(await next.state.systemSetup == .managed)
        #expect(await connections(next) == [peer])
    }

    @Test func aLaunchThatNeverReachesThePickerDoesNotConsumeTheSetupRequest() async throws {
        defer { clean() }
        try await request()
        let interrupted = try runtime()
        try await interrupted.restorePairing(registration: record, client: record.client, allowMigration: true)
        #expect(await interrupted.state.systemSetup == .presenting(peer))
        let relaunch = try runtime()
        try await relaunch.restorePairing(registration: record, client: record.client, allowMigration: true)
        #expect(await relaunch.state.systemSetup == .presenting(peer))
        #expect(await connections(relaunch).isEmpty)
        #expect(await relaunch.beginAccessoryMigration(id: peer.id))
        #expect(await !relaunch.beginAccessoryMigration(id: peer.id))
        await relaunch.completeAccessoryMigration(id: peer.id, authorized: false)
        #expect(await connections(relaunch) == [peer])
        let next = try runtime()
        try await next.restorePairing(registration: record, client: record.client, allowMigration: true)
        #expect(await next.state.systemSetup == .available)
    }

    @Test func aBackgroundLaunchAlwaysRestoresImmediatelyAndKeepsTheRequestForLater() async throws {
        defer { clean() }
        try await request()
        let launch = try runtime()
        try await launch.restorePairing(registration: record, client: record.client, allowMigration: false)
        #expect(await connections(launch) == [peer])
        #expect(await launch.state.systemSetup == .scheduled)
        await launch.setForeground(true)
        await launch.scheduleAccessoryMigration(false)
        let next = try runtime()
        try await next.restorePairing(registration: record, client: record.client, allowMigration: true)
        #expect(await next.state.systemSetup == .available)
        #expect(await connections(next) == [peer])
    }

    @Test func dismissingSetupKeepsTheRegistrationAndDoesNotShowThePickerAgain() async throws {
        defer { clean() }
        try await request()
        let launch = try runtime()
        try await launch.restorePairing(registration: record, client: record.client, allowMigration: true)
        await launch.completeAccessoryMigration(id: peer.id, authorized: false)
        #expect(await launch.registeredPeer == peer.id)
        #expect(await connections(launch) == [peer])
        let next = try runtime()
        try await next.restorePairing(registration: record, client: record.client, allowMigration: true)
        #expect(await next.state.systemSetup == .available)
        #expect(await connections(next) == [peer])
    }

    @Test func noMigrationForAPendingRegistrationOrAnUnrelatedDevice() async throws {
        defer { clean() }
        try await request()
        var pending = record
        pending.confirmed = false
        let unconfirmed = try runtime()
        let invalid = pending
        await #expect(throws: WireError.malformed) {
            try await unconfirmed.restorePairing(registration: invalid, client: invalid.client, allowMigration: true)
        }
        #expect(await unconfirmed.state.systemSetup == .unavailable)
        #expect(await connections(unconfirmed).isEmpty)
        await unconfirmed.reconcileSystemAccessories([peer.id])
        #expect(await unconfirmed.state.systemSetup == .unavailable)
        await unconfirmed.systemAccessoryRemoved(peer.id)
        #expect(await unconfirmed.state.systemSetup == .unavailable)
        #expect(await unconfirmed.registeredPeer == nil)
        #expect(await unconfirmed.state.issue == nil)
        let retry = try runtime()
        try await retry.restorePairing(registration: record, client: record.client)
        #expect(await retry.state.systemSetup == .scheduled)
        try await request()
        let other = try runtime()
        let another = Peer(id: UUID(), name: peer.name)
        let otherRecord = Registration(id: another.id, name: another.name, address: record.address,
            client: record.client, confirmed: true)
        try await other.restorePairing(registration: otherRecord, client: record.client, allowMigration: true)
        #expect(await other.state.systemSetup == .available)
        #expect(await connections(other) == [another])
    }

    @Test func removalWhileTerminatedNeedsANewSystemSelectionAndTheSameRegistration() async throws {
        defer { clean() }
        let current = try runtime()
        let g = ConnectedGlasses(runtime: current, peer: peer)
        try await g.connect()
        await current.confirmSystemAccessory(peer.id)
        await current.reconcileSystemAccessories([UUID(), peer.id])
        #expect(await current.state.connection.ready)
        await current.reconcileSystemAccessories([UUID()])
        #expect(await current.state.systemSetup == .authorizationRequired)
        await current.findGlasses()
        #expect(await current.state.connection == .disconnected(peer.name))
        let mismatch = SetupFailure(message: PairingError.differentGlasses.localizedDescription, requiresExplanation: true)
        await #expect(throws: mismatch) {
            try await current.setUpAccessory(id: UUID(), name: peer.name) { _ in }
        }
        let setup = Task { try await current.setUpAccessory(id: peer.id, name: peer.name) { _ in } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await current.state.connection != .connecting(peer.name), ContinuousClock.now < deadline {
            await Task.yield()
        }
        await current.handle(.opened(g.id, peer))
        try await g.proveRegistration()
        try await setup.value
        #expect(await current.state.systemSetup == .managed)
        let next = try runtime()
        try await next.restorePairing(registration: record, client: record.client)
        #expect(await connections(next) == [peer])
    }

    @Test func interruptedAuthorizationOffersTheSavedPairWithoutConnectingUntilSelected() async throws {
        defer { clean() }
        let first = try runtime()
        try await first.restorePairing(registration: record, client: record.client)
        await first.confirmSystemAccessory(peer.id)
        await first.systemAccessoryRemoved(peer.id)

        let current = try runtime()
        let g = ConnectedGlasses(runtime: current, peer: peer)
        try await g.open()
        await current.reconcileSystemAccessories([UUID()])
        #expect(await current.state.systemSetup == .authorizationRequired)
        await current.reconcileSystemAccessories([UUID(), peer.id], withClassicIdentifier: [peer.id])
        #expect(await current.state.systemSetup == .verificationRequired(peer))
        #expect(await current.state.hasClassicIdentifier == nil)
        #expect(await !current.state.canFindAccessory)
        await current.reconnect()
        await current.findGlasses()
        await current.handle(.opened(UUID(), peer))
        #expect(await current.state.connection == .disconnected(peer.name))
        #expect(await connections(current).isEmpty)
        let setup = Task {
            try await current.setUpAccessory(id: peer.id, name: peer.name) { _ in }
        }
        defer { setup.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await current.state.connection != .connecting(peer.name), ContinuousClock.now < deadline {
            await Task.yield()
        }
        await current.handle(.opened(g.id, peer))
        try await g.proveRegistration()
        try await setup.value
        #expect(await current.state.systemSetup == .managed)
        #expect(await current.state.connection.ready)
    }

    @Test func renewedPermissionCannotSurviveAnotherRemovalOrARelaunchWithoutVerification() async throws {
        defer { clean() }
        let current = try runtime()
        try await current.restorePairing(registration: record, client: record.client)
        await current.confirmSystemAccessory(peer.id)
        await current.systemAccessoryRemoved(peer.id)
        await current.reconcileSystemAccessories([peer.id])
        #expect(await current.state.systemSetup == .verificationRequired(peer))
        #expect(await current.state.issue == nil)
        let next = try runtime()
        try await next.restorePairing(registration: record, client: record.client)
        #expect(await next.state.systemSetup == .authorizationRequired)
        #expect(await connections(next).isEmpty)
        await current.reconcileSystemAccessories([])
        #expect(await current.state.systemSetup == .authorizationRequired)
        await current.reconcileSystemAccessories([peer.id])
        await current.systemAccessoryRemoved(peer.id)
        #expect(await current.state.systemSetup == .authorizationRequired)
        #expect(await current.registeredPeer == peer.id)
    }

    @Test func aSecondRemovalDuringSystemSetupCancelsThePendingConnection() async throws {
        defer { clean() }
        let current = try runtime()
        let g = ConnectedGlasses(runtime: current, peer: peer)
        try await g.connect()
        await current.confirmSystemAccessory(peer.id)
        await current.systemAccessoryRemoved(peer.id)
        let setup = Task { try await current.setUpAccessory(id: peer.id, name: peer.name) { _ in } }
        defer { setup.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await current.state.connection != .connecting(peer.name), ContinuousClock.now < deadline {
            await Task.yield()
        }
        await current.handle(.opened(g.id, peer))
        await current.systemAccessoryRemoved(peer.id)
        #expect(await current.state.connection == .disconnected(peer.name))
        #expect(await current.state.systemSetup == .authorizationRequired)
        await current.handle(.opened(UUID(), peer))
        #expect(await current.state.connection == .disconnected(peer.name))
    }

    @Test func cancellingSelectionOfAnApprovedPairKeepsItsExistingPermission() async throws {
        defer { clean() }
        let current = try runtime()
        try await current.restorePairing(registration: record, client: record.client)
        await current.confirmSystemAccessory(peer.id)
        await current.handle(.failed(peer, "Out of range"))
        _ = await connections(current)
        let setup = Task {
            try await current.setUpAccessory(id: peer.id, name: peer.name) { _ in
                Issue.record("Unexpected verification without a connection")
            }
        }
        defer { setup.cancel() }
        var output = current.output.makeAsyncIterator()
        guard case .connect = await output.next() else {
            Issue.record("Missing connection request")
            return
        }
        setup.cancel()
        await #expect(throws: CancellationError.self) { try await setup.value }
        #expect(await current.state.systemSetup == .managed)
        let next = try runtime()
        try await next.restorePairing(registration: record, client: record.client)
        #expect(await connections(next) == [peer])
    }

    @Test func replacingTheLinkDuringPickerSetupRequiresANewSelection() async throws {
        defer { clean() }
        let current = try runtime()
        let g = ConnectedGlasses(runtime: current, peer: peer)
        try await g.connect()
        await current.confirmSystemAccessory(peer.id)
        await current.systemAccessoryRemoved(peer.id)
        let setup = Task {
            try await current.setUpAccessory(id: peer.id, name: peer.name) { _ in
                Issue.record("Unexpected iOS confirmation on a replacement link")
            }
        }
        defer { setup.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await current.state.connection != .connecting(peer.name), ContinuousClock.now < deadline {
            await Task.yield()
        }
        await current.handle(.opened(g.id, peer))
        await current.handle(.opened(UUID(), peer))
        #expect(await current.state.connection == .disconnected(peer.name))
        #expect(await current.state.systemSetup == .authorizationRequired)
        await #expect(throws: SetupFailure.self) { try await setup.value }
        #expect(await current.state.issue == nil)
    }

    @Test(arguments: [true, false])
    func theSystemMustFinishAuthorizationBeforeFeaturesBecomeAvailable(granted: Bool) async throws {
        defer { clean() }
        let current = try runtime()
        let g = ConnectedGlasses(runtime: current, peer: peer)
        try await g.connect()
        await current.confirmSystemAccessory(peer.id)
        await current.systemAccessoryRemoved(peer.id)
        _ = try await g.messages(on: 15)
        let (answers, sender) = AsyncStream<Bool>.makeStream()
        let (started, start) = AsyncStream<Data>.makeStream()
        let setup = Task {
            try await current.setUpAccessory(id: peer.id, name: peer.name) { address in
                start.yield(address)
                start.finish()
                for await answer in answers {
                    if !answer { throw PairingError.authenticationFailed }
                    return
                }
                throw CancellationError()
            }
        }
        defer {
            setup.cancel()
            sender.finish()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await current.state.connection != .connecting(peer.name), ContinuousClock.now < deadline {
            await Task.yield()
        }
        await current.handle(.opened(g.id, peer))
        try await g.proveRegistration()
        let address = try #require(await started.first { _ in true })
        #expect(await current.state.diagnostics.contains {
            $0.message == "Registration verified. Waiting for iOS approval"
        })
        #expect(address == Data([2, 3, 4, 5, 6, 7]))
        try await g.receive(15, GlassesSettingsTests().status.encoded)
        #expect(await !current.state.connection.ready)
        #expect(await current.state.info.battery == nil)
        #expect(try await g.messages(on: 15).isEmpty)
        let pendingLaunch = try runtime()
        try await pendingLaunch.restorePairing(registration: record, client: record.client)
        #expect(await connections(pendingLaunch).isEmpty)
        sender.yield(granted)
        if granted {
            try await setup.value
            #expect(await current.state.connection.ready)
            #expect(await current.state.info.battery == 91)
            #expect(await current.state.systemSetup == .managed)
            #expect(try await g.messages(on: 15).contains { $0.type == 1 })
        } else {
            await #expect(throws: PairingError.authenticationFailed) { try await setup.value }
            #expect(await current.state.connection == .disconnected(peer.name))
            #expect(await current.state.systemSetup == .authorizationRequired)
            #expect(await current.state.info.battery == nil)
            await current.handle(.unavailable(.poweredOff))
            #expect(await current.state.issue == nil)
            await current.reconnect()
            #expect(await connections(current).isEmpty)
        }
    }
}

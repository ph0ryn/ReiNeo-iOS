import Foundation
import Testing

@testable import ReiNeoKit

struct AccessorySetupTests {
    @Test(arguments: [false, true])
    func radioLossClearsUnconfirmedTarget(opened: Bool) async throws {
        let g = ConnectedGlasses()
        let setup = Task { try await g.runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) { _ in } }
        defer { setup.cancel() }
        var output = g.runtime.output.makeAsyncIterator()
        guard case .connect = await output.next() else {
            Issue.record("Missing connection request")
            return
        }
        if opened { await g.runtime.handle(.opened(g.id, g.peer)) }
        await g.runtime.handle(.unavailable(.poweredOff))
        await g.runtime.handle(.available)
        await g.runtime.request(.stopScan)
        var cancelled: [UUID] = []
        while let command = await output.next() {
            if case .stopScan = command { break }
            switch command {
            case .cancel(let id) where opened: cancelled.append(id)
            case .cancelSelection(let id) where !opened: cancelled.append(id)
            case .connect: Issue.record("Reconnected without selection")
            default: break
            }
        }
        #expect(cancelled == [opened ? g.id : g.peer.id])
        await #expect(throws: SetupFailure.self) { try await setup.value }
    }

    @Test func pairingDiagnosticsExcludeNamesAndRemainVisible() async throws {
        let g = ConnectedGlasses(runtime: GlassesRuntime(voice: SpeechService().client, deleteRegistration: {}))
        let record = Registration(id: g.peer.id, name: "Private device name",
            address: Data(count: 6), client: Data(count: 6), confirmed: true)
        try await g.runtime.restorePairing(registration: record, client: record.client)
        let message = await g.runtime.state.diagnostics.last?.message
        #expect(message == "Connecting to glasses")
    }

    enum Stage: CaseIterable { case authenticating, bonding, verifying, authorizing }

    private func startPairing(_ g: ConnectedGlasses, through stage: Stage) async throws {
        let fixture = DeviceSessionTests()
        let address = fixture.address
        var output = g.runtime.output.makeAsyncIterator()
        guard case .connect = await output.next() else {
            Issue.record("Missing connection request")
            return
        }
        await g.runtime.handle(.opened(g.id, g.peer))
        await g.input(.status(address + [0] + Data(count: 6)))
        await g.input(.subscribed)
        if stage == .authenticating { return }
        let client = try #require(await g.runtime.pairingClient)
        try await g.receive(16, TLV(0x11, TLV(17, address).encoded).encoded)
        await g.input(.bytes(.ble, try fixture.confirmation(client)))
        if stage == .bonding { return }
        await g.input(.bonded)
        if stage == .authorizing { await g.input(.status(address + [2] + client)) }
    }

    @Test(arguments: Stage.allCases)
    func failedFirstPairingLeavesNoRegistration(_ stage: Stage) async throws {
        let g = ConnectedGlasses(runtime: GlassesRuntime(voice: SpeechService().client,
            savePairingClient: { _ in },
            saveRegistration: { _ in Issue.record("Saved an unfinished pairing") }))
        let setup = Task {
            try await g.runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) { verified in
                #expect(verified == DeviceSessionTests().address)
                throw CancellationError()
            }
        }
        defer { setup.cancel() }
        try await startPairing(g, through: stage)
        if stage == .authorizing {
            await #expect(throws: CancellationError.self) { try await setup.value }
        } else {
            await g.runtime.expire(g.id)
            await #expect(throws: SetupFailure.self) { try await setup.value }
        }
        #expect(await g.runtime.registeredPeer == nil)
        #expect(await g.runtime.state.connection == .unpaired)
    }

    enum Readback: CaseIterable { case registered, cancelled, disconnected, replaced, timedOut, readError }

    @Test(arguments: Readback.allCases)
    func pendingRegistrationReadIsBoundToTheCurrentSetup(_ result: Readback) async throws {
        let suite = "ReiNeoTests.Pairing." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let g = ConnectedGlasses(runtime: GlassesRuntime(voice: SpeechService().client,
            defaults: try #require(UserDefaults(suiteName: suite)),
            savePairingClient: { _ in },
            saveRegistration: { record in #expect(result == .registered && record.confirmed) }))
        let address = DeviceSessionTests().address
        let setup = Task {
            try await g.runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) { verified in
                #expect(result == .registered && verified == address)
            }
        }
        defer { setup.cancel() }
        try await startPairing(g, through: .verifying)
        let client = try #require(await g.runtime.pairingClient)
        await g.input(.status(address + [0] + Data(count: 6)))
        #expect(await g.runtime.registeredPeer == nil)
        #expect(await !g.runtime.state.connection.ready)
        switch result {
        case .cancelled: setup.cancel()
        case .disconnected: await g.runtime.handle(.closed(g.id, "Disconnected"))
        case .replaced: await g.runtime.handle(.opened(UUID(), g.peer))
        case .timedOut: await g.runtime.expire(g.id)
        case .readError: await g.runtime.handle(.problem(g.id, "Bluetooth read failed"))
        case .registered: break
        }
        if result == .cancelled {
            await #expect(throws: CancellationError.self) { try await setup.value }
        } else if result != .registered {
            await #expect(throws: SetupFailure.self) { try await setup.value }
        }
        try await Task.sleep(for: .milliseconds(500))
        await g.runtime.request(.stopScan)
        var reads: [UUID] = []
        for await command in g.runtime.output {
            if case .stopScan = command { break }
            if case .read(let id) = command { reads.append(id) }
        }
        if result == .registered {
            #expect(reads == [g.id, g.id])
            await g.input(.status(address + [2] + client))
            try await setup.value
            #expect(await g.runtime.state.connection.ready)
        } else {
            #expect(reads == [g.id])
            #expect(await g.runtime.registeredPeer == nil)
            #expect(await g.runtime.state.connection == .unpaired)
        }
    }

    enum Failure: CaseIterable { case owner, timeout, disconnect, radio, failed, unexpectedState }

    @Test(arguments: Failure.allCases)
    func pickerOwnsAttemptFailures(_ failure: Failure) async throws {
        let g = ConnectedGlasses()
        let setup = Task {
            try await g.runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) { _ in }
        }
        defer { setup.cancel() }
        var output = g.runtime.output.makeAsyncIterator()
        guard case .connect(_, false) = await output.next() else {
            Issue.record("Expected initial connection without reconnect options")
            return
        }
        if failure != .failed { await g.runtime.handle(.opened(g.id, g.peer)) }
        switch failure {
        case .owner:
            await g.input(.status(Data(count: 6) + [2] + Data(count: 6)))
            setup.cancel() // Picker dismissal must not mask an already recorded ownership failure.
        case .timeout:
            await g.runtime.expire(g.id)
            let timeout = "Connection timed out during checking pairing status"
            #expect(await g.runtime.state.diagnostics.contains { $0.message == timeout })
        case .radio: await g.runtime.handle(.unavailable(.poweredOff))
        case .failed: await g.runtime.handle(.failed(g.peer, "Unreachable"))
        case .unexpectedState: await g.input(.bonded)
        case .disconnect: await g.runtime.handle(.closed(g.id, "Disconnected"))
        }
        do {
            try await setup.value
            Issue.record("Setup unexpectedly succeeded")
        } catch let error as SetupFailure {
            #expect(error.requiresExplanation == (failure == .owner || failure == .unexpectedState))
            if failure == .owner { #expect(error.message == PairingError.differentOwner.localizedDescription) }
            #expect(await g.runtime.state.diagnostics.contains { $0.message.contains(error.message) })
        }
        #expect(await g.runtime.state.issue == nil)
    }

    func registered(_ g: ConnectedGlasses) async throws {
        let registration = Registration(
            id: g.peer.id, name: g.peer.name, address: Data([2, 3, 4, 5, 6, 7]),
            client: Data([2, 4, 6, 8, 10, 12]), confirmed: true)
        try await g.runtime.restorePairing(registration: registration, client: registration.client)
        await g.runtime.handle(.failed(g.peer, "Not connected"))
    }

    @Test func systemSelectionCanOnlyFinishAfterTheRegisteredGlassesProveTheirIdentity() async throws {
        let g = ConnectedGlasses()
        try await registered(g)
        let setup = Task {
            try await g.runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) { address in
                #expect(address == Data([2, 3, 4, 5, 6, 7]))
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await g.runtime.state.retryAt != nil, ContinuousClock.now < deadline { await Task.yield() }
        await g.runtime.handle(.opened(g.id, g.peer))
        try await g.proveRegistration()
        try await setup.value
        #expect(await g.runtime.state.connection.ready)
    }

    @Test func anIOSPickerSelectionCannotReplaceTheRegisteredGlasses() async throws {
        let g = ConnectedGlasses()
        try await registered(g)
        let mismatch = SetupFailure(message: PairingError.differentGlasses.localizedDescription, requiresExplanation: true)
        await #expect(throws: mismatch) {
            try await g.runtime.setUpAccessory(id: UUID(), name: g.peer.name) { _ in }
        }
        #expect(await g.runtime.state.connection.name == g.peer.name)
    }

    @Test func cancellingIOSPickerDropsTheOutstandingSelectionAndRejectsTheLateConnection() async throws {
        let g = ConnectedGlasses()
        let setup = Task { try await g.runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) { _ in } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await g.runtime.state.connection == .unpaired, ContinuousClock.now < deadline { await Task.yield() }
        #expect(await g.runtime.state.connection == .connecting(g.peer.name))
        setup.cancel()
        await #expect(throws: CancellationError.self) { try await setup.value }
        #expect(await g.runtime.state.connection == .unpaired)
        await g.runtime.handle(.opened(g.id, g.peer))
        #expect(await g.runtime.state.connection == .unpaired)
        await g.runtime.findGlasses()
        await g.runtime.handle(.found(g.peer))
        await g.runtime.pair(g.peer)
        await g.runtime.handle(.failed(g.peer, "Retry failed"))
        #expect(await g.runtime.state.issue == "Retry failed")
    }
}

private extension GlassesRuntime {
    var pairingClient: Data? { device?.registration?.client }
}

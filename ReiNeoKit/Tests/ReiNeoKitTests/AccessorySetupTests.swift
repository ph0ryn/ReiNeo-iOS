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

    @Test func pairingDiagnosticsExcludeNamesAndRemainVisible() async {
        let g = ConnectedGlasses(runtime: GlassesRuntime(voice: SpeechService().client, deleteRegistration: {}))
        await g.runtime.restore(Registration(id: g.peer.id, name: "Private device name",
            address: Data(count: 6), client: Data(count: 6), confirmed: false))
        let message = await g.runtime.state.diagnostics.last?.message
        #expect(message == "Cleared incomplete pairing")
        if let message { #expect(!TraceCapture.sensitive(message)) }
    }

    enum Stage: CaseIterable { case bonding, authenticating, verifying, authorizing }

    @Test(arguments: Stage.allCases)
    func failedFirstPairingLeavesNoRegistration(_ stage: Stage) async throws {
        let g = ConnectedGlasses(runtime: GlassesRuntime(voice: SpeechService().client,
            savePairingClient: { _ in },
            saveRegistration: { _ in Issue.record("Saved an unfinished pairing") }))
        let fixture = DeviceSessionTests()
        let address = fixture.address
        let setup = Task {
            try await g.runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) { verified in
                #expect(verified == address)
                throw CancellationError()
            }
        }
        defer { setup.cancel() }
        var output = g.runtime.output.makeAsyncIterator()
        guard case .connect = await output.next() else {
            Issue.record("Missing connection request")
            return
        }
        await g.runtime.handle(.opened(g.id, g.peer))
        await g.input(.status(address + [0] + Data(count: 6)))
        if stage != .bonding {
            await g.input(.bonded)
            await g.input(.subscribed)
        }
        if stage == .verifying || stage == .authorizing {
            let client = try #require(await g.runtime.pairingClient)
            try await g.receive(16, TLV(0x11, TLV(17, address).encoded).encoded)
            await g.input(.bytes(.ble, try fixture.confirmation(client)))
            if stage == .authorizing { await g.input(.status(address + [2] + client)) }
        }
        if stage == .authorizing {
            await #expect(throws: CancellationError.self) { try await setup.value }
        } else {
            await g.runtime.expire(g.id)
            await #expect(throws: SetupFailure.self) { try await setup.value }
        }
        #expect(await g.runtime.registeredPeer == nil)
        #expect(await g.runtime.state.connection == .unpaired)
    }

    enum Failure: CaseIterable { case owner, timeout, disconnect, radio, failed, unexpectedState }

    @Test(arguments: Failure.allCases, [false, true])
    func pickerOwnsAttemptFailures(_ failure: Failure, approved: Bool) async throws {
        let g = ConnectedGlasses()
        let setup = Task {
            if approved { return try await g.runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) }
            return try await g.runtime.setUpAccessory(id: g.peer.id, name: g.peer.name) { _ in }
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
            _ = try await setup.value
            Issue.record("Setup unexpectedly succeeded")
        } catch let error as SetupFailure {
            #expect(error.requiresExplanation == (failure == .owner || failure == .unexpectedState))
            if failure == .owner { #expect(error.message == PairingError.differentOwner.localizedDescription) }
            #expect(await g.runtime.state.diagnostics.contains { $0.message.contains(error.message) })
        }
        #expect(await g.runtime.state.issue == nil)
    }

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
        let mismatch = SetupFailure(message: PairingError.differentGlasses.localizedDescription, requiresExplanation: true)
        await #expect(throws: mismatch) {
            try await g.runtime.setUpAccessory(id: UUID(), name: g.peer.name)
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

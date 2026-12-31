import Foundation
import Testing

@testable import ReiNeoKit

struct ConnectionTests {
    @Test func idleRadioChangesAreSilentButSearchFailuresClearOnRecovery() async {
        let runtime = GlassesRuntime()
        await runtime.handle(.unavailable(.poweredOff))
        #expect(await runtime.state.bluetoothUnavailable)
        #expect(await runtime.state.issue == nil)
        await runtime.handle(.available)
        await runtime.findGlasses()
        await runtime.handle(.unavailable(.poweredOff))
        #expect(await runtime.state.issue == BluetoothUnavailable.poweredOff.message)
        await runtime.handle(.available)
        #expect(await runtime.state.issue == nil)
        await runtime.findGlasses()
        await runtime.handle(.unavailable(.resetting))
        #expect(await runtime.state.issue == nil)
    }

    @Test(arguments: [BluetoothUnavailable.unauthorized, .unsupported, .other("Unavailable"), .poweredOff])
    func registeredPairExpectsBluetoothAndRecoveryPreservesUnrelatedIssues(_ reason: BluetoothUnavailable) async throws {
        let runtime = GlassesRuntime()
        let saved = Registration(id: peer.id, name: peer.name, address: address, client: address, confirmed: true)
        try await runtime.restorePairing(registration: saved, client: address)
        await runtime.handle(.unavailable(reason))
        #expect(await runtime.state.issue == reason.message)
        await runtime.report("Unrelated")
        await runtime.handle(.available)
        #expect(await runtime.state.issue == "Unrelated")
    }

    @Test func pickerCannotRunWhileBluetoothIsOff() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.setForeground(true)
        await g.runtime.handle(.unavailable(.poweredOff))
        #expect(await !g.runtime.state.canFindAccessory)
        #expect(await g.runtime.state.issue == BluetoothUnavailable.poweredOff.message)
        await g.runtime.handle(.available)
        #expect(await g.runtime.state.issue == nil)
        await g.runtime.handle(.waiting(g.peer.id))
        #expect(await g.runtime.state.canFindAccessory)
    }

    @Test func registeredGlassesCanUseTheSystemPickerWhileBLEIsWaiting() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.setForeground(true)
        await g.runtime.handle(.closed(g.id, "Out of range"))
        await g.runtime.handle(.waiting(g.peer.id))
        #expect(await g.runtime.state.connection == .waiting(g.peer.name))
        await g.runtime.pairAccessory()
        await g.runtime.request(.stopScan)
        var picks = 0
        for await action in g.runtime.output {
            if case .stopScan = action { break }
            if case .pickAccessory(let id) = action {
                #expect(id == g.peer.id)
                picks += 1
            }
        }
        #expect(picks == 1)
        #expect(await !g.runtime.state.mfiVerified)
        #expect(await g.runtime.state.connection == .waiting(g.peer.name))
        await g.runtime.handle(.accessoryPickerFailed(UUID(), "Unrelated"))
        #expect(await g.runtime.state.accessory == .disconnected)
        await g.runtime.handle(.accessoryPickerFailed(g.peer.id, "Not found"))
        #expect(await g.runtime.state.accessory == .unavailable("Not found"))
        #expect(await g.runtime.state.connection == .waiting(g.peer.name))
        await g.runtime.handle(.opened(UUID(), g.peer))
        #expect(await !g.runtime.state.canFindAccessory)
        await g.runtime.handle(.accessoryPickerFailed(g.peer.id, "Stale"))
        #expect(await g.runtime.state.accessory != .unavailable("Stale"))
    }

    @Test func searchAndRevocationBlockBothThePickerAndItsLateFailure() async throws {
        let domain = "test.accessory.picker.\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
        let defaults = try #require(UserDefaults(suiteName: domain))
        let g = ConnectedGlasses(runtime: GlassesRuntime(voice: SpeechService().client, defaults: defaults))
        await g.runtime.setForeground(true)
        #expect(await !g.runtime.state.canFindAccessory)
        try await g.connect()
        await g.runtime.confirmSystemAccessory(g.peer.id)
        await g.runtime.handle(.closed(g.id, "Out of range"))
        await g.runtime.handle(.waiting(g.peer.id))
        #expect(await g.runtime.state.canFindAccessory)
        await g.runtime.findGlasses()
        #expect(await !g.runtime.state.canFindAccessory)
        await g.runtime.pairAccessory()
        await g.runtime.stopSearching()
        await g.runtime.systemAccessoryRemoved(g.peer.id)
        #expect(await !g.runtime.state.canFindAccessory)
        await g.runtime.pairAccessory()
        await g.runtime.handle(.accessoryPickerFailed(g.peer.id, "Stale"))
        #expect(await g.runtime.state.accessory == .disconnected)
        let end = UUID()
        await g.runtime.request(.cancel(end))
        for await action in g.runtime.output {
            if case .pickAccessory = action { Issue.record("Unavailable accessory picker opened") }
            if case .cancel(end) = action { break }
        }
    }

    @Test func foregroundAndRefreshRecheckMFiWithoutASecondBLEConnection() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        func checks() async -> Int {
            await g.runtime.request(.stopScan)
            var result = 0
            for await action in g.runtime.output {
                if case .stopScan = action { break }
                if case .monitorAccessory(let id, let peer, _) = action {
                    #expect(id == g.id && peer.id == g.peer.id)
                    result += 1
                }
            }
            return result
        }
        _ = await checks()
        await g.runtime.handle(.accessory(g.id, .unavailable("Not ready")))
        await g.runtime.setForeground(true)
        #expect(await checks() == 1)
        await g.runtime.setForeground(false)
        #expect(await checks() == 0)
        await g.runtime.refresh()
        #expect(await checks() == 1)
        #expect(await g.runtime.state.connection.ready)
    }

    @Test func anAccessoryPickerIsInteractiveAndOnlyForAnAuthenticatedPeer() async throws {
        let g = ConnectedGlasses()
        func requested() async -> Bool {
            await g.runtime.pairAccessory()
            await g.runtime.request(.stopScan)
            var picked = false
            for await action in g.runtime.output {
                if case .stopScan = action { break }
                if case .pickAccessory = action { picked = true }
            }
            return picked
        }
        await g.runtime.setForeground(true)
        #expect(await !requested())
        try await g.connect()
        #expect(await requested())
        await g.runtime.setForeground(false)
        #expect(await !requested())
        await g.runtime.handle(.accessory(g.id, .connected("proto")))
        await g.runtime.setForeground(true)
        #expect(await !requested())
    }

    @Test func deliveryAccountingIsScopedToTheAuthenticatedConnection() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        let before = await g.runtime.state.delivery
        #expect(before.pending > 0)
        let handshakeAck = try Frame(number: 1, bus: 16, payload: Data(), isAck: true).encode()
        await g.runtime.handle(.input(g.id, .bytes(.ble, handshakeAck)))
        #expect(await g.runtime.state.delivery == before)
        let queries = try await g.frames(on: 6)
        let firstReply = try #require(queries.first?.acknowledgment).encode()
        await g.runtime.handle(.input(g.id, .bytes(.ble, firstReply)))
        let confirmed = await g.runtime.state.delivery
        #expect(confirmed.pending == before.pending - 1)
        #expect(confirmed.confirmed == 1)
        await g.runtime.handle(.closed(g.id, "offline"))
        #expect(await g.runtime.state.delivery == DeliveryReport())
        await g.runtime.handle(.input(g.id, .bytes(.ble, firstReply)))
        #expect(await g.runtime.state.delivery == DeliveryReport())
    }

    @Test func aPendingOSConnectionCanContinueOrBeRestartedWithoutLosingRegistration() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.handle(.closed(g.id, "Out of range"))
        await g.runtime.handle(.waiting(UUID()))
        #expect(await g.runtime.state.connection == .connecting(g.peer.name))
        await g.runtime.handle(.waiting(g.peer.id))
        #expect(await g.runtime.state.connection == .waiting(g.peer.name))
        await g.runtime.reconnect()
        #expect(await g.runtime.state.connection == .connecting(g.peer.name))
        await g.runtime.handle(.opened(g.id, g.peer))
        try await g.authenticate()
        await g.runtime.handle(.waiting(g.peer.id))
        #expect(await g.runtime.state.connection.ready)
    }

    @Test func earlyMFiInputRemainsPendingUntilBLEProofAndRegistrationAreVerified() async throws {
        let g = ConnectedGlasses()
        try await g.open()
        // Delimit the commands sent before the first GATT response.
        await g.runtime.request(.stopScan)
        var monitoring = false
        for await command in g.runtime.output {
            if case .stopScan = command { break }
            if case .monitorAccessory(let id, _, _) = command, id == g.id { monitoring = true }
        }
        #expect(monitoring)
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(15, GlassesSettingsTests().status.encoded, on: .mfi)
        #expect(await g.runtime.state.info.battery == nil)
        #expect(await !g.runtime.state.mfiVerified)
        try await g.authenticate()
        #expect(await g.runtime.state.info.battery == 91)
        #expect(await g.runtime.state.mfiVerified)
    }

    @Test func overflowingTheRestoredInputQueueRetriesWithoutReplayingOldReports() async throws {
        let g = ConnectedGlasses()
        try await g.open()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        let report = GlassesSettingsTests().status.encoded
        for _ in 0..<128 { try await g.receive(15, report, on: .mfi) }
        #expect(await g.runtime.state.connection == .authenticating(g.peer.name))
        try await g.receive(15, report)
        await g.runtime.handle(.closed(g.id, "Pending disconnect"))
        #expect(await g.runtime.state.connection == .disconnected(g.peer.name))
        #expect(await g.runtime.state.retryAt != nil)

        await g.runtime.handle(.connectionOpportunity(g.peer.id))
        #expect(await g.runtime.state.connection == .connecting(g.peer.name))
        let next = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        await g.runtime.handle(.opened(next.id, next.peer))
        try await next.authenticate()
        #expect(await g.runtime.state.info.battery == nil)
        try await next.receive(15, report)
        #expect(await g.runtime.state.info.battery == 91)
    }

    @Test func anOverflowDuringAnExplicitSelectionDoesNotRetryWithoutTheUser() async throws {
        let g = ConnectedGlasses()
        try await g.open()
        await g.runtime.handle(.closed(g.id, "Disconnected"))
        await g.runtime.findGlasses()
        await g.runtime.handle(.found(g.peer))
        await g.runtime.pair(g.peer)
        let selection = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        await g.runtime.handle(.opened(selection.id, g.peer))
        try #require(await g.runtime.state.connection == .authenticating(g.peer.name))
        for _ in 0..<129 { try await selection.receive(15, Data()) }
        #expect(await g.runtime.state.connection == .disconnected(g.peer.name))
        #expect(await g.runtime.state.retryAt == nil)
    }

    @Test func malformedMFiMessagesDoNotCountAsVerifiedTraffic() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(15, Data([0xff]), on: .mfi)
        #expect(await !g.runtime.state.mfiVerified)
        try await g.receive(6, CapabilityPacket.response("OK", [:]).encoded(), on: .mfi)
        #expect(await g.runtime.state.mfiVerified)
    }

    @Test func aPeripheralWakeSpeedsUpPendingRetryForTheCorrectRegistrationOnly() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.handle(.problem(g.id, "GATT service interrupted"))
        #expect(await g.runtime.state.retryAt != nil)
        await g.runtime.handle(.connectionOpportunity(UUID()))
        #expect(await g.runtime.state.retryAt != nil)
        await g.runtime.handle(.connectionOpportunity(g.peer.id))
        #expect(await g.runtime.state.retryAt == nil)
        #expect(await g.runtime.state.connection == .connecting(g.peer.name))
        await g.runtime.handle(.unavailable(.poweredOff))
        await g.runtime.handle(.connectionOpportunity(g.peer.id))
        #expect(await g.runtime.state.connection == .disconnected(g.peer.name))
    }

    let peer = Peer(id: UUID(), name: "RayNeo")
    let address = Data([2, 3, 4, 5, 6, 7])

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

    @Test func transientConnectionFailuresRetryOnlyRegisteredGlasses() async throws {
        let runtime = GlassesRuntime()
        let saved = Registration(id: peer.id, name: peer.name, address: address, client: address, confirmed: true)
        try await runtime.restorePairing(registration: saved, client: saved.client)
        await runtime.handle(.failed(peer, "Timed out"))
        #expect(await runtime.state.retryAt != nil)
        await runtime.reconnect()
        #expect(await runtime.state.retryAt == nil)
        await runtime.handle(.opened(UUID(), peer))
        await runtime.handle(.unavailable(.poweredOff))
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

    @Test func unconfirmedRegistrationCannotReconnect() async {
        let runtime = GlassesRuntime(voice: SpeechService().client, deleteRegistration: {})
        let partial = Registration(id: peer.id, name: peer.name, address: address, client: address, confirmed: false)
        await #expect(throws: WireError.malformed) {
            try await runtime.restorePairing(registration: partial, client: partial.client)
        }
        await runtime.reconnect()
        #expect(await runtime.registeredPeer == nil)
        #expect(await runtime.state.issue == nil)
        let issue = await runtime.state.issue
        await runtime.handle(.failed(peer, "Previous attempt"))
        #expect(await runtime.state.issue == issue)
        let stale = UUID()
        await runtime.handle(.opened(stale, peer))
        #expect(await runtime.state.connection == .unpaired)
        await runtime.request(.stopScan)
        var canceled = false
        for await command in runtime.output {
            if case .stopScan = command { break }
            if case .cancel(stale) = command { canceled = true }
        }
        #expect(canceled)
        await runtime.findGlasses()
        await runtime.handle(.found(peer))
        await runtime.pair(peer)
        #expect(await runtime.state.connection == .connecting(peer.name))
        await runtime.handle(.opened(UUID(), peer))
        #expect(await runtime.state.connection == .authenticating(peer.name))
    }

    @Test func repeatingTheSameLinkEventPreservesTheRunningSession() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        try await glasses.receive(15, GlassesSettingsTests().status.encoded)
        await glasses.runtime.handle(.opened(glasses.id, glasses.peer))
        #expect(await glasses.runtime.state.connection.ready)
        #expect(await glasses.runtime.state.info.battery == 91)
    }

    @Test func aStaleDisconnectCannotTearDownANewConnection() async throws {
        let runtime = GlassesRuntime()
        let old = UUID()
        let new = UUID()
        let saved = Registration(id: peer.id, name: peer.name, address: address, client: address, confirmed: true)
        try await runtime.restorePairing(registration: saved, client: saved.client)
        await runtime.handle(.opened(old, peer))
        await runtime.handle(.opened(new, peer))
        await runtime.handle(.closed(old, "Old connection"))
        await runtime.handle(.input(old, .status(address + [0] + address)))
        #expect(await runtime.state.connection == .authenticating(peer.name))
        #expect(await runtime.state.issue == nil)
        await runtime.handle(.input(new, .status(address + [2] + Data(count: 6))))
        #expect(await runtime.state.issue == PairingError.differentOwner.localizedDescription)
        #expect(await runtime.state.connection == .disconnected(peer.name))
    }

    @Test func onlyLoggedWritesFromTheCurrentConnectionReachTheRecorder() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await g.runtime.captureRelayInputs(writer)
        await g.runtime.handle(.written(g.id, .ble, Data([0])))
        await g.runtime.applyMac(try RelaySettings(key: Data(0..<32), logs: true))
        await g.runtime.handle(.written(UUID(), .mfi, Data([1])))
        await g.runtime.handle(.written(g.id, .mfi, Data([2])))
        await g.runtime.handle(.written(g.id, .ble, Data([3])))
        writer.finish()
        var recorded: [Data] = []
        for await event in stream {
            if case .bytes(g.id, _, .written, let bytes, _) = event { recorded.append(bytes) }
        }
        #expect(recorded == [Data([2]), Data([3])])
    }

    @Test func onlyTheFirstValidMessageVerifiesAnOpenAccessory() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        func verifications() async -> Int {
            await g.runtime.request(.stopScan)
            var count = 0
            for await command in g.runtime.output {
                if case .stopScan = command { break }
                if case .accessoryVerified(g.id, _) = command { count += 1 }
            }
            return count
        }
        try await g.receive(6, Data(), on: .mfi)
        try await g.receive(15, GlassesSettingsTests().status.encoded)
        #expect(await verifications() == 0)
        for _ in 0..<2 { try await g.receive(15, GlassesSettingsTests().status.encoded, on: .mfi) }
        #expect(await verifications() == 1)
        await g.runtime.handle(.accessory(g.id, .disconnected))
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(15, GlassesSettingsTests().status.encoded, on: .mfi)
        #expect(await verifications() == 1)
    }

    @Test func accessoryWriteReceiptsOnlyCompleteWhenTheFinalByteIsAccepted() throws {
        var queue = WriteQueue()
        try queue.append(Data(0...9), receipt: 104)
        try queue.append(Data([7, 8]))
        try queue.append(Data([1]), receipt: 106)
        #expect(queue.consume(3) == nil)
        #expect(queue.prefix(100) == Data(3...9))
        #expect(queue.consume(6) == nil)
        #expect(queue.consume(1) == 104)
        #expect(queue.consume(2) == nil)
        #expect(queue.consume(1) == 106)
        #expect(queue.prefix(30) == nil)
    }

    @Test func bluetoothWriteQueuePreservesFrameOrderAndStopsOnBackpressure() throws {
        var queue = WriteQueue()
        try queue.append(Data(0...8))
        try queue.append(Data([12, 13]))
        #expect(queue.prefix(4) == Data(0...3))
        queue.consume(3)
        #expect(queue.prefix(4) == Data(3...6))
        queue.consume(4)
        #expect(queue.prefix(4) == Data([7, 8]))
        queue.consume(2)
        #expect(queue.prefix(4) == Data([12, 13]))
        queue.consume(2)
        #expect(queue.prefix(4) == nil)
        #expect(throws: WireError.tooLarge) { try queue.append(Data(count: 1_048_577)) }
        #expect(queue.prefix(4) == nil)
    }
}

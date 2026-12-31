import Foundation
import Synchronization
import Testing

@testable import ReiNeoKit

extension GlassesRuntime {
    var macGeneration: UUID { macRelay.generation }

    func captureRelayInputs(_ writer: AsyncStream<RelayInput>.Continuation) {
        macRelay.attach(writer)
    }

    fileprivate func saturateRelay(_ id: UUID) {
        let input = RelayInput.bytes(id, .ble, .received, Data([1]), .now)
        for _ in 0..<4098 { record(input) }
        record(.glasses(nil, false))
        consumedRecords(32)
        record(input)
    }
}

struct MacRuntimeTests {
    @Test func relaySettingsRequireTheProtocolPort() {
        #expect(throws: RelayError.invalidPort) { try RelaySettings(key: Data(0..<32), port: 33968) }
    }

    @Test(.timeLimit(.minutes(1)))
    func readFailurePreservesPairingAndLogsUntilExplicitReset() async throws {
        let saved = try RelaySettings(key: Data(0..<32), control: true, logs: true)
        let unavailable = Mutex(true)
        let store = MacStore(read: {
            if unavailable.withLock({ $0 }) { throw Keychain.Failure(status: -1) }
            return saved
        }, save: { _ in Issue.record("Overwrote inaccessible pairing") }, delete: {
            #expect(!unavailable.withLock { $0 })
        })
        let runtime = GlassesRuntime(voice: SpeechService().client, macStore: store)
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        await runtime.loadMac()
        #expect(await runtime.state.mac.keyError != nil)
        #expect(await !runtime.state.mac.enabled)
        await #expect(throws: (any Error).self) { try await runtime.createMacPairing() }
        unavailable.withLock { $0 = false }
        await runtime.refreshMacLink()
        #expect(await runtime.state.mac.keyError == nil)
        #expect(await runtime.state.mac.enabled)
        async let reset: Void = runtime.resetMacLink()
        for await event in stream {
            guard case .resetLogs(let reply) = event else { continue }
            #expect(await !runtime.state.mac.enabled)
            await #expect(throws: (any Error).self) { try await runtime.createMacPairing() }
            await #expect(throws: (any Error).self) { try await runtime.allowMac(.logs, true) }
            reply.resume()
            break
        }
        try await reset
        writer.finish()
        #expect(await !runtime.state.mac.paired)
    }

    @Test func permissionsAreUpdatedIndependently() async throws {
        let saved = Mutex<RelaySettings?>(nil)
        let store = MacStore(read: { saved.withLock { $0 } },
            save: { next in saved.withLock { $0 = next } }, delete: {})
        let runtime = GlassesRuntime(voice: SpeechService().client, macStore: store)
        try await runtime.createMacPairing()
        async let control: Void = runtime.allowMac(.control, true)
        async let logs: Void = runtime.allowMac(.logs, true)
        _ = try await (control, logs)
        #expect(saved.withLock { $0?.control == true && $0?.logs == true })
        try await runtime.allowMac(.control, false)
        #expect(await runtime.state.mac.logs)
        #expect(await !runtime.state.mac.control)
    }

    enum Change: CaseIterable { case revoke, reset, replaceKey, timeout, enqueued }

    @Test(.timeLimit(.minutes(1)), arguments: Change.allCases, [Link.ble, .mfi])
    func delayedRemoteWriteHasOnlyOneDecision(_ change: Change, link: Link) async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        let runtime = g.runtime
        if link == .mfi { await runtime.handle(.accessory(g.id, .connected("fixture"))) }
        let key = Data(0..<32)
        await runtime.applyMac(try RelaySettings(key: key, control: true))
        let generation = await runtime.macGeneration
        async let result = runtime.performRemoteSend(
            id: UUID(), link: link, bytes: Data([1]), expectedGeneration: generation)
        for await command in runtime.output {
            guard case .remoteWrite(let pending, _, _) = command else { continue }
            #expect(pending.link == link)
            switch change {
            case .enqueued:
                pending.enqueue { .queued }
                await runtime.applyMac(nil)
            case .revoke: await runtime.applyMac(try RelaySettings(key: key, logs: true))
            case .replaceKey: await runtime.applyMac(try RelaySettings(key: Data(1...32), control: true))
            case .reset: await runtime.applyMac(nil)
            case .timeout: _ = await result
            }
            pending.enqueue {
                Issue.record("Queued a stale or duplicate write")
                return .queued
            }
            break
        }
        let reply = await result
        if change == .enqueued {
            #expect(reply.result == .queued(connection: g.id, link: link, bytes: 1))
        } else {
            guard case .error(.stale, _, nil) = reply.result else {
                Issue.record("Expected stale, got \(reply)")
                return
            }
        }
    }

    @Test func drainingAfterTheLastDroppedPacketRecordsTheGapOnce() async {
        let relay = MacRelay()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        relay.attach(writer)
        let input = RelayInput.bytes(UUID(), .ble, .received, Data([1]), .now)
        for _ in 0..<4098 { relay.record(input) }
        relay.consumed(4096)
        writer.finish()
        var gaps: [Int] = []
        for await item in stream {
            if case .gap(let count) = item { gaps.append(count) }
        }
        #expect(gaps == [2])
    }

    @Test func droppingTheRuntimeFinishesItsRecorderAfterAllQueuedEvents() async {
        final class Termination: Sendable { let observed = Mutex(false) }
        let termination = Termination()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        writer.onTermination = { _ in termination.observed.withLock { $0 = true } }
        var runtime: GlassesRuntime? = GlassesRuntime()
        await runtime?.captureRelayInputs(writer)
        await runtime?.saturateRelay(UUID())
        runtime = nil
        #expect(termination.observed.withLock { $0 })
        writer.finish()
        var events: [String] = []
        for await input in stream {
            switch input {
            case .bytes: events.append("data")
            case .gap(let count): events.append("gap \(count)")
            case .glasses(nil, false): events.append("disconnected")
            default: Issue.record("Unexpected recorder input")
            }
        }
        #expect(events.count == 4099)
        #expect(events.suffix(3) == ["gap 2", "disconnected", "data"])
    }

    @Test func remoteSendRequiresControlPermissionAndQueuesOnActualLink() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        let key = Data(0..<32)

        await runtime.applyMac(try RelaySettings(key: key, control: false, logs: true))
        let logOnly = await runtime.macGeneration
        let denied = await runtime.performRemoteSend(
            id: UUID(), link: .ble, bytes: Data([1, 2, 3]), expectedGeneration: logOnly)
        guard case .error(.disabled, _, _) = denied.result else {
            Issue.record("Expected disabled, got \(denied)")
            return
        }

        await runtime.applyMac(try RelaySettings(key: key, control: true, logs: false))
        let controlOnly = await runtime.macGeneration
        let stale = await runtime.performRemoteSend(
            id: UUID(), link: .ble, bytes: Data([1, 2, 3]), expectedGeneration: logOnly)
        guard case .error(.stale, _, _) = stale.result else {
            Issue.record("Expected stale, got \(stale)")
            return
        }

        let mfiMissing = await runtime.performRemoteSend(
            id: UUID(), link: .mfi, bytes: Data([1, 2, 3]), expectedGeneration: controlOnly)
        guard case .error(.linkUnavailable, _, _) = mfiMissing.result else {
            Issue.record("Expected link_unavailable, got \(mfiMissing)")
            return
        }

        // Simulate controller receiving `.remoteWrite` and confirming `.queued`
        let reqID = UUID()
        let responder = Task {
            for await command in runtime.output {
                if case .remoteWrite(let pending, let conn, let data) = command {
                    #expect(pending.link == .ble)
                    #expect(conn == glasses.id)
                    #expect(data == Data([0xaa, 0xbb]))
                    pending.enqueue { .queued }
                    break
                }
            }
        }
        let queued = await runtime.performRemoteSend(
            id: reqID, link: .ble, bytes: Data([0xaa, 0xbb]), expectedGeneration: controlOnly)
        await responder.value
        #expect(queued.id == reqID)
        #expect(queued.result == .queued(connection: glasses.id, link: .ble, bytes: 2))

        await runtime.handle(.closed(glasses.id, "test"))
        let disconnected = await runtime.performRemoteSend(
            id: UUID(), link: .ble, bytes: Data([1]), expectedGeneration: controlOnly)
        guard case .error(.noGlasses, _, _) = disconnected.result else {
            Issue.record("Expected no_glasses, got \(disconnected)")
            return
        }
    }

    @Test func concurrentRemoteSendReturnsBusyWithoutDroppingFirstRequest() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.applyMac(try RelaySettings(key: Data(0..<32), control: true, logs: false))
        let gen = await runtime.macGeneration

        let firstID = UUID()
        let (sawFirst, notifyFirst) = AsyncStream<PendingRemoteWrite>.makeStream()
        let watcher = Task {
            for await command in runtime.output {
                if case .remoteWrite(let pending, _, _) = command {
                    notifyFirst.yield(pending)
                    notifyFirst.finish()
                    break
                }
            }
        }

        async let firstResult = runtime.performRemoteSend(
            id: firstID, link: .ble, bytes: Data([1, 2]), expectedGeneration: gen)

        var iterator = sawFirst.makeAsyncIterator()
        let pending = try #require(await iterator.next())
        await watcher.value

        let secondResult = await runtime.performRemoteSend(
            id: UUID(), link: .ble, bytes: Data([3, 4]), expectedGeneration: gen)
        guard case .error(.busy, _, _) = secondResult.result else {
            Issue.record("Expected busy, got \(secondResult)")
            return
        }

        pending.enqueue { .queued }
        #expect(await firstResult.result == .queued(connection: glasses.id, link: .ble, bytes: 2))
    }
}

import Foundation
import Synchronization
import Testing

@testable import ReiNeoKit

extension GlassesRuntime {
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
    @Test func droppingTheRuntimeFinishesItsRecorderAfterAllQueuedEvents() async {
        final class Termination: Sendable { let observed = Mutex(false) }
        let termination = Termination()
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        writer.onTermination = { _ in termination.observed.withLock { $0 = true } }
        var runtime: GlassesRuntime? = GlassesRuntime()
        await runtime?.captureRelayInputs(writer)
        await runtime?.saturateRelay(UUID())
        #expect(await runtime?.state.mac.missed == 2)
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

        let logOnly = await runtime.applyMac(try RelaySettings(key: key, control: false, logs: true))
        let denied = await runtime.performRemoteSend(
            id: UUID(), link: .ble, bytes: Data([1, 2, 3]), expectedGeneration: logOnly)
        guard case .error(.disabled, _, _) = denied.result else {
            Issue.record("Expected disabled, got \(denied)")
            return
        }

        let controlOnly = await runtime.applyMac(try RelaySettings(key: key, control: true, logs: false))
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
                if case .remoteWrite(let id, let conn, let link, let data) = command {
                    #expect(id == reqID)
                    #expect(conn == glasses.id)
                    #expect(link == .ble)
                    #expect(data == Data([0xaa, 0xbb]))
                    await runtime.handle(.remoteWrite(id, .queued))
                    break
                }
            }
        }
        let queued = await runtime.performRemoteSend(
            id: reqID, link: .ble, bytes: Data([0xaa, 0xbb]), expectedGeneration: controlOnly)
        await responder.value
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
        let gen = await runtime.applyMac(try RelaySettings(key: Data(0..<32), control: true, logs: false))

        let firstID = UUID()
        let (sawFirst, notifyFirst) = AsyncStream<Void>.makeStream()
        let watcher = Task {
            for await command in runtime.output {
                if case .remoteWrite(let id, _, _, _) = command, id == firstID {
                    notifyFirst.yield()
                    notifyFirst.finish()
                    break
                }
            }
        }

        async let firstResult = runtime.performRemoteSend(
            id: firstID, link: .ble, bytes: Data([1, 2]), expectedGeneration: gen)

        var iterator = sawFirst.makeAsyncIterator()
        _ = await iterator.next()
        await watcher.value

        let secondResult = await runtime.performRemoteSend(
            id: UUID(), link: .ble, bytes: Data([3, 4]), expectedGeneration: gen)
        guard case .error(.busy, _, _) = secondResult.result else {
            Issue.record("Expected busy, got \(secondResult)")
            return
        }

        await runtime.handle(.remoteWrite(firstID, .queued))
        #expect(await firstResult.result == .queued(connection: glasses.id, link: .ble, bytes: 2))
    }
}

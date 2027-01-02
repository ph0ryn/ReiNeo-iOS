import Foundation
import Synchronization
import Testing

@testable import ReiNeoKit

final class SyntheticMuse: MuseStream {
    let reads = AsyncStream<MuseRead>.makeStream()
    let written = Mutex<[Data]>([])
    let services = Mutex<[MuseDestination]>([])
    let cancelled = Mutex(false)

    var connector: MuseConnector {
        MuseConnector { [self] endpoint in
            services.withLock { $0.append(endpoint) }
            return self
        }
    }

    func send(_ bytes: Data) async throws { written.withLock { $0.append(bytes) } }

    func read(maximum: Int) async throws -> MuseRead {
        var iterator = reads.stream.makeAsyncIterator()
        guard let next = await iterator.next() else { throw CancellationError() }
        guard next.bytes.count <= maximum else { throw WireError.tooLarge }
        return next
    }

    func cancel() {
        cancelled.withLock { $0 = true }
        reads.continuation.finish()
    }
}

extension ConnectedGlasses {
    func muse(_ message: Muse, on link: Link = .ble) async throws {
        try await receive(28, message.encoded(), on: link)
    }

    struct OutgoingMuse {
        let frame: Frame
        let packet: Muse
        let link: Link
        let receipt: UInt16?
    }

    func outgoingMuse(waitFor count: Int = 0) async throws -> [OutgoingMuse] {
        var items: [OutgoingMuse] = []
        for _ in 0..<100 {
            await runtime.request(.stopScan)
            for await command in runtime.output {
                if case .stopScan = command { break }
                guard case .write(id, let link, let data, let stamp) = command else { continue }
                var decoder = FrameDecoder()
                for result in decoder.append(data) {
                    let frame = try result.get()
                    guard !frame.isAck, frame.bus == 28 else { continue }
                    items.append(
                        OutgoingMuse(frame: frame, packet: try Muse(frame.payload), link: link, receipt: stamp))
                }
            }
            if items.count >= count { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        return items
    }
}

private extension GlassesRuntime {
    var downloadDeadline: ContinuousClock.Instant? { museLink?.streams[14]?.expiry.end }
}

struct MuseRuntimeTests {
    let suite = "ReiNeoTests.Muse." + UUID().uuidString
    let stream = SyntheticMuse()
    let caps = ["small.muse.main": "1.0.0.0"]
    let start = Muse.open(14, 0, host: "api.muse.ai", port: 443)

    func runtime(
        _ service: SpeechService = SpeechService(), connector: MuseConnector? = nil,
        network: @escaping @Sendable () -> AsyncStream<Bool> = { AsyncStream { $0.finish() } }
    ) throws -> GlassesRuntime {
        let cloud = RayNeoCloud(client: CloudTests().credentials) { _ in throw CloudError.cancelled }
        let settings = try #require(UserDefaults(suiteName: suite))
        return GlassesRuntime(
            voice: service.client, cloud: cloud, defaults: settings, muse: connector ?? stream.connector, network: network)
    }

    func cleanup() { UserDefaults.standard.removePersistentDomain(forName: suite) }

    func setup(service: SpeechService = SpeechService()) async throws -> ConnectedGlasses {
        let g = try ConnectedGlasses(runtime: runtime(service))
        try await g.connect()
        try await g.receive(6, CapabilityPacket.response("OK", caps).encoded())
        try await g.muse(.ready(true))
        _ = try await g.outgoingMuse()
        return g
    }

    @Test func relayStartsAfterSupportIsConfirmedAndAcceptsReadyInEitherOrder() async throws {
        defer { cleanup() }
        let g = try ConnectedGlasses(runtime: runtime())
        try await g.connect()
        try await g.muse(start)
        #expect(try await g.outgoingMuse().isEmpty)
        #expect(stream.services.withLock { $0.isEmpty })
        try await g.receive(6, CapabilityPacket.response("OK", caps).encoded())
        #expect(await g.runtime.appCapabilities["app.muse.main"] == "1.0.0.0")
        let enabled = try await g.outgoingMuse()
        #expect(enabled.map(\.packet).contains(.enabled(true)))
        try await g.muse(.ready(true))
        #expect(try await g.outgoingMuse().map(\.packet) == [.readyAck])
        let same = try ConnectedGlasses(runtime: runtime(), peer: g.peer)
        try await same.connect()
        try await same.muse(.ready(true))
        try await same.receive(6, CapabilityPacket.update(caps).encoded())
        let restored = try await same.outgoingMuse()
        #expect(restored.map(\.packet).contains(.enabled(true)))
        #expect(restored.map(\.packet).contains(.readyAck))
        #expect(await same.runtime.state.muse.ready)
        #expect(stream.services.withLock { $0.isEmpty })
        try await same.receive(6, CapabilityPacket.response("OK", [:]).encoded())
        #expect(await !same.runtime.state.muse.ready)
    }

    @Test func aRelaunchedRelayAcceptsTheGlassesNextOpenWithoutAnotherReady() async throws {
        defer { cleanup() }
        let g = try ConnectedGlasses(runtime: runtime())
        try await g.connect()
        try await g.receive(6, CapabilityPacket.response("OK", caps).encoded())
        _ = try await g.outgoingMuse()

        try await g.muse(.close(133, 0))
        try await g.muse(.status(enabled: nil, state: 4))
        try await g.muse(.status(enabled: nil, state: 3))
        try await g.muse(.open(134, 0, host: "api.muse.ai", port: 443))
        #expect(try await g.outgoingMuse(waitFor: 1).map(\.packet) == [.opened(134, true)])
        #expect(stream.services.withLock { $0 } == [.api])
        #expect(await g.runtime.state.muse.openStreams == 1)
        #expect(await !g.runtime.state.muse.ready)

        try await g.muse(.ready(true))
        #expect(try await g.outgoingMuse().map(\.packet) == [.readyAck])
        #expect(await g.runtime.state.muse.openStreams == 1)
    }

    @Test func aDisabledRelayOrAnUnapprovedDestinationStillRejectsOpen() async throws {
        defer { cleanup() }
        let g = try ConnectedGlasses(runtime: runtime())
        try await g.connect()
        try await g.receive(6, CapabilityPacket.update(caps).encoded())
        _ = try await g.outgoingMuse()
        try await g.muse(.open(14, 0, host: "api.muse.ai", port: 80))
        #expect(try await g.outgoingMuse().map(\.packet) == [.opened(14, false), .error(14, 1)])
        try await g.muse(.status(enabled: false, state: 0))
        try await g.muse(start)
        #expect(try await g.outgoingMuse().map(\.packet) == [.opened(14, false), .error(14, 1)])
        #expect(stream.services.withLock { $0.isEmpty })
    }

    @Test func setupDistinguishesStoredTokenPairingAndCurrentRelayReadiness() async throws {
        defer { cleanup() }
        let g = try await setup()
        await g.runtime.setForeground(true)
        await g.runtime.refreshMuse()
        #expect(try await g.outgoingMuse().isEmpty)
        try await g.muse(.status(enabled: nil, state: 3))
        try await g.muse(.tokenStatus(0, 1))
        await g.runtime.refreshMuse()
        #expect(try await g.outgoingMuse().isEmpty)
        try await g.muse(.pairingStatus(1))
        await g.runtime.refreshMuse()
        let requests = try await g.outgoingMuse().map(\.packet)
        #expect(requests == [.getStatus, .getTokenStatus, .getPairingMode])
        let status = await g.runtime.state.muse
        #expect(status.tokenSaved == true && status.paired == false && status.pairingMode == false)
        #expect(status.ready && status.status == 3)
        await g.runtime.saveMuseToken("invalid")
        #expect(try await g.outgoingMuse().isEmpty)
        let token = "mgst_example-test-only"
        await g.runtime.saveMuseToken(token)
        #expect(try await g.outgoingMuse().map(\.packet) == [.token(token)])
        await g.runtime.setMusePairing(true)
        #expect(try await g.outgoingMuse().isEmpty)
        try await g.muse(.tokenResult(3))
        #expect(await g.runtime.state.muse.tokenSaved == true)
        #expect(await g.runtime.state.muse.issue != nil)
        await g.runtime.setMusePairing(true)
        #expect(try await g.outgoingMuse().map(\.packet) == [.pairing(true)])
        try await g.muse(.pairingStatus(0))
        #expect(await g.runtime.state.muse.pairingMode == true)
        try await g.muse(.pairingResult(0))
        try await g.muse(.pairingResult(3))
        #expect(await g.runtime.state.muse.paired == true)
        try await g.muse(.pairingResult(1))
        #expect(await g.runtime.state.muse.paired == false)
        #expect(await g.runtime.state.diagnostics.allSatisfy { !$0.message.contains(token) })
        let contents = UserDefaults(suiteName: suite)?.persistentDomain(forName: suite)
        #expect(!String(describing: contents).contains(token))
    }

    @Test func museNotificationsSyncBeforePairingAndReadyWithoutIPhoneSharing() async throws {
        defer { cleanup() }
        let g = try ConnectedGlasses(runtime: runtime())
        try await g.connect()
        await g.runtime.handle(.ancs(g.id, false))
        _ = try await g.messages(on: 21)

        try await g.receive(6, CapabilityPacket.response("OK", caps).encoded())
        #expect(try await g.messages(on: 21) == [Message(type: 0x53, object: ["muse notification": true])])
        #expect(await !g.runtime.state.muse.ready)
        #expect(await g.runtime.state.muse.paired == nil)

        try await g.receive(6, CapabilityPacket.update(caps).encoded())
        try await g.muse(.tokenStatus(1, 1))
        try await g.muse(.tokenStatus(0, 0))
        try await g.muse(.ready(true))
        #expect(try await g.messages(on: 21).isEmpty)
        #expect(await g.runtime.state.ancs == false)
        #expect(await !g.runtime.state.notificationDisplayEnabled)
    }

    @Test func museNotificationChoiceIsSharedAcrossConnectionsAndLeavesChatOpen() async throws {
        defer { cleanup() }
        let g = try await setup()
        await g.runtime.setForeground(true)
        try await g.muse(start)
        #expect(try await g.outgoingMuse(waitFor: 1).map(\.packet) == [.opened(14, true)])
        let off = try Message(type: 0x53, object: ["muse notification": false])
        await g.runtime.setMuseNotifications(false)
        #expect(try await g.messages(on: 21) == [off])
        #expect(await g.runtime.state.notifications.museEnabled == false)
        #expect(await g.runtime.state.muse.openStreams == 1)
        #expect(!stream.cancelled.withLock { $0 })
        await g.runtime.handle(.closed(g.id, "Disconnected"))

        let other = try ConnectedGlasses(runtime: runtime())
        try await other.connect()
        #expect(try await other.messages(on: 21).map(\.type) == [0x11])
        try await other.receive(6, CapabilityPacket.update(caps).encoded())
        #expect(try await other.messages(on: 21) == [off])
        await other.runtime.setForeground(true)
        try await other.muse(.status(enabled: nil, state: 4))
        _ = try await other.outgoingMuse()
        await other.runtime.setMuseNotifications(true)
        #expect(try await other.messages(on: 21) == [Message(type: 0x53, object: ["muse notification": true])])
        #expect(await other.runtime.state.notifications.museEnabled == true)
        await other.runtime.setMuseNotifications(false)
        #expect(try await other.outgoingMuse().isEmpty)
        #expect(await other.runtime.state.muse.status == 4)
    }

    @Test(arguments: [CapabilityPacket.response("OK", [:]), .update(["small.muse.main": "0.9.0.0"])])
    func unsupportedGlassesGetMuseOffWithoutOverwritingTheSavedChoice(_ report: CapabilityPacket) async throws {
        defer { cleanup() }
        let g = try ConnectedGlasses(runtime: runtime())
        try await g.connect()
        #expect(try await g.messages(on: 21).map(\.type) == [0x11])
        await g.runtime.setForeground(true)
        try await g.receive(6, CapabilityPacket.update(["small.navigation.main": "1.0.0.0"]).encoded())
        #expect(try await g.messages(on: 21).isEmpty)
        try await g.receive(6, report.encoded())
        #expect(try await g.messages(on: 21) == [Message(type: 0x53, object: ["muse notification": false])])
        await g.runtime.setMuseNotifications(true)
        #expect(try await g.messages(on: 21).isEmpty)
        try await g.receive(6, CapabilityPacket.update(caps).encoded())
        #expect(try await g.messages(on: 21) == [Message(type: 0x53, object: ["muse notification": true])])
    }

    @Test func bleWindowWaitsForTransportAcknowledgmentAndDefersCloseUntilTheLastChunk() async throws {
        defer { cleanup() }
        let g = try await setup()
        try await g.muse(start)
        _ = try await g.outgoingMuse(waitFor: 1)
        for i in 1...9 { stream.reads.continuation.yield(.init(bytes: Data([UInt8(i)]), end: i == 9)) }
        let burst = try await g.outgoingMuse(waitFor: 8)
        try #require(burst.count == 8)
        #expect(burst.allSatisfy { $0.frame.needsAck && $0.link == .ble })
        #expect(burst.map(\.packet) == (1...8).map { .data(14, UInt32($0), Data([UInt8($0)])) })
        try await g.muse(.ack(Data([0, 0, 0])))
        #expect(try await g.outgoingMuse().isEmpty)
        func acknowledge(_ frame: Frame) async throws {
            let ack = try #require(frame.acknowledgment)
            await g.runtime.handle(.input(g.id, .bytes(.ble, try ack.encode())))
        }
        let firstDeadline = try #require(await g.runtime.downloadDeadline)
        try await acknowledge(burst[1].frame)
        #expect(await g.runtime.downloadDeadline == firstDeadline)
        let last = try #require(try await g.outgoingMuse(waitFor: 1).first)
        #expect(last.packet == .data(14, 9, Data([9])))
        for part in burst { try await acknowledge(part.frame) }
        let lastDeadline = try #require(await g.runtime.downloadDeadline)
        #expect(lastDeadline > firstDeadline)
        #expect(try await g.outgoingMuse().isEmpty)
        try await acknowledge(last.frame)
        #expect(await g.runtime.downloadDeadline == nil)
        #expect(try await g.outgoingMuse(waitFor: 1).map(\.packet) == [.close(14, 0)])
        #expect(await g.runtime.state.muse.openStreams == 0)
    }

    @Test func mfiWritesWaitForOSCompletionAndAStaleReceiptCannotReleaseAnotherChunk() async throws {
        defer { cleanup() }
        let g = try await setup()
        await g.runtime.handle(.accessory(g.id, .connected("com.rayneo.venus.pub")))
        try await g.receive(6, CapabilityPacket.response("OK", caps).encoded(), on: .mfi)
        _ = try await g.outgoingMuse()
        try await g.muse(start, on: .mfi)
        _ = try await g.outgoingMuse(waitFor: 1)
        stream.reads.continuation.yield(.init(bytes: Data(count: 1024), end: false))
        stream.reads.continuation.yield(.init(bytes: Data([2]), end: false))
        let first = try await g.outgoingMuse(waitFor: 1)
        try #require(first.count == 1)
        let number = try #require(first[0].receipt)
        #expect(!first[0].frame.needsAck && first[0].link == .mfi)
        await g.runtime.handle(.written(UUID(), .mfi, Data([0]), receipt: number))
        #expect(try await g.outgoingMuse().isEmpty)
        await g.runtime.handle(.written(g.id, .mfi, Data([0]), receipt: number))
        let last = try await g.outgoingMuse(waitFor: 1)
        #expect(last.map(\.packet) == [.data(14, 2, Data([2]))])
        await g.runtime.handle(.accessory(g.id, .disconnected))
        #expect(stream.cancelled.withLock { $0 })
        #expect(await g.runtime.state.connection.ready)
        #expect(try await g.outgoingMuse().map(\.packet) == [.error(14, 2)])
    }

    @Test func closingABlockedStreamReleasesTheBLEWindowForAnIndependentConnection() async throws {
        defer { cleanup() }
        let next = SyntheticMuse()
        let connector = MuseConnector { [stream] destination in destination == .api ? stream : next }
        let g = try ConnectedGlasses(runtime: runtime(connector: connector))
        try await g.connect()
        try await g.receive(6, CapabilityPacket.response("OK", caps).encoded())
        try await g.muse(.ready(true))
        _ = try await g.outgoingMuse()
        try await g.muse(start)
        _ = try await g.outgoingMuse(waitFor: 1)
        for _ in 1...8 { stream.reads.continuation.yield(.init(bytes: Data([4]), end: false)) }
        #expect(try await g.outgoingMuse(waitFor: 8).count == 8)
        try await g.muse(.open(15, 0, host: "hatch.metaaivm.com", port: 443))
        #expect(try await g.outgoingMuse(waitFor: 1).map(\.packet) == [.opened(15, true)])
        next.reads.continuation.yield(.init(bytes: Data([1]), end: false))
        try await g.muse(.close(14, 0))
        #expect(try await g.outgoingMuse(waitFor: 1).map(\.packet) == [.data(15, 1, Data([1]))])
        #expect(stream.cancelled.withLock { $0 })
        #expect(!next.cancelled.withLock { $0 })
        await g.runtime.handle(.closed(g.id, "Transport lost"))
        #expect(next.cancelled.withLock { $0 })
        #expect(await g.runtime.state.muse.openStreams == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func lateSocketCompletionCannotReplaceAReusedStreamNumber() async throws {
        defer { cleanup() }
        let pending = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let newer = SyntheticMuse()
        let connector = MuseConnector { [stream] destination in
            if destination == .api {
                await withCheckedContinuation { continuation in pending.continuation.yield(continuation) }
                return stream
            }
            return newer
        }
        let g = try ConnectedGlasses(runtime: runtime(connector: connector))
        try await g.connect()
        try await g.receive(6, CapabilityPacket.response("OK", caps).encoded())
        try await g.muse(.ready(true))
        _ = try await g.outgoingMuse()
        try await g.muse(start)
        var iterator = pending.stream.makeAsyncIterator()
        let old = try #require(await iterator.next())
        try await g.muse(.close(14, 0))
        try await g.muse(.open(14, 0, host: "hatch.metaaivm.com", port: 443))
        #expect(try await g.outgoingMuse(waitFor: 1).map(\.packet) == [.opened(14, true)])
        old.resume()
        for _ in 0..<40 where !stream.cancelled.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(stream.cancelled.withLock { $0 })
        #expect(!newer.cancelled.withLock { $0 })
        #expect(try await g.outgoingMuse().isEmpty)
        await g.runtime.handle(.closed(g.id, "Transport lost"))
        #expect(newer.cancelled.withLock { $0 })
        #expect(await g.runtime.state.muse.openStreams == 0)
        #expect(await !g.runtime.state.muse.ready)
    }

    @Test func goingOfflineEndsSocketsAndRecoveryAcceptsOpenWithoutRestartingTheRelay() async throws {
        defer { cleanup() }
        let changes = AsyncStream<Bool>.makeStream()
        defer { changes.continuation.finish() }
        let next = SyntheticMuse()
        let connector = MuseConnector { [stream] destination in destination == .api ? stream : next }
        let g = try ConnectedGlasses(runtime: runtime(connector: connector, network: { changes.stream }))
        try await g.connect()
        try await g.receive(6, CapabilityPacket.response("OK", caps).encoded())
        try await g.muse(.ready(true))
        _ = try await g.outgoingMuse()
        try await g.muse(start)
        _ = try await g.outgoingMuse(waitFor: 1)
        changes.continuation.yield(false)
        changes.continuation.yield(false)
        #expect(try await g.outgoingMuse(waitFor: 1).map(\.packet) == [.offline])
        #expect(stream.cancelled.withLock { $0 })
        #expect(await !g.runtime.state.muse.ready)
        #expect(await g.runtime.state.muse.openStreams == 0)
        let reopen = Muse.open(15, 0, host: "hatch.metaaivm.com", port: 443)
        try await g.muse(reopen)
        #expect(try await g.outgoingMuse().map(\.packet) == [.opened(15, false), .error(15, 1)])
        changes.continuation.yield(true)
        for await state in await g.runtime.updates() where state.muse.online == true { break }
        #expect(try await g.outgoingMuse().isEmpty)
        #expect(await !g.runtime.state.muse.ready)
        try await g.muse(reopen)
        #expect(try await g.outgoingMuse(waitFor: 1).map(\.packet) == [.opened(15, true)])
        try await g.muse(.ready(true))
        #expect(try await g.outgoingMuse().map(\.packet) == [.readyAck])
    }

    @Test func unknownEndpointGetsAnExplicitRefusalAndValidStreamsRejectGaps() async throws {
        defer { cleanup() }
        let g = try await setup()
        try await g.muse(.open(10, 0, host: "127.0.0.1", port: 443))
        #expect(try await g.outgoingMuse().map(\.packet) == [.opened(10, false), .error(10, 1)])
        #expect(stream.services.withLock { $0.isEmpty })
        try await g.muse(start)
        #expect(try await g.outgoingMuse(waitFor: 1).map(\.packet) == [.opened(14, true)])
        #expect(stream.services.withLock { $0 } == [.api])
        #expect(await g.runtime.state.muse.openStreams == 1)
        let first = Muse.data(14, 1, Data([9, 0, 3]))
        try await g.muse(first)
        try await g.muse(first)
        try await g.muse(.data(14, 2, Data([8, 7])))
        for _ in 0..<30 where stream.written.withLock({ $0.count }) < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(stream.written.withLock { $0 } == [Data([9, 0, 3]), Data([8, 7])])
        try await g.muse(.data(14, 4, Data([0])))
        #expect(try await g.outgoingMuse().map(\.packet) == [.error(14, 2)])
        #expect(stream.cancelled.withLock { $0 })
        #expect(await g.runtime.state.muse.openStreams == 0)
        #expect(await g.runtime.state.connection.ready)
    }

    @Test func losingMFiClearsPendingMuseRefreshSoReconnectedMFiCanRefreshImmediately() async throws {
        defer { cleanup() }
        let g = try await setup()
        await g.runtime.handle(.accessory(g.id, .connected("com.rayneo.venus.pub")))
        try await g.receive(6, CapabilityPacket.response("OK", caps).encoded(), on: .mfi)
        #expect(await g.runtime.state.mfiVerified)
        _ = try await g.outgoingMuse()

        await g.runtime.refreshMuse()
        #expect(try await g.outgoingMuse().map(\.packet) == [.getStatus, .getTokenStatus, .getPairingMode])

        await g.runtime.handle(.accessory(g.id, .notFound))
        await g.runtime.handle(.accessory(g.id, .connected("com.rayneo.venus.pub")))
        try await g.receive(6, CapabilityPacket.response("OK", caps).encoded(), on: .mfi)
        #expect(await g.runtime.state.mfiVerified)
        _ = try await g.outgoingMuse()

        await g.runtime.refreshMuse()
        #expect(try await g.outgoingMuse().map(\.packet) == [.getStatus, .getTokenStatus, .getPairingMode])
    }
}

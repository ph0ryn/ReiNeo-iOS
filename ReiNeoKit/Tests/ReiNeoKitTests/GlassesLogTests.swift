import Foundation
import Testing

@testable import ReiNeoKit

extension GlassesRuntime {
    fileprivate func blockLogSend() { state.connection = .unlinking("RayNeo") }

    fileprivate var logAlarm: ContinuousClock.Instant? { logJob?.timeout.end }

    fileprivate var logWindow: (id: UUID, expires: ContinuousClock.Instant)? {
        guard let logJob else { return nil }
        return (logJob.id, logJob.expires)
    }
}

struct GlassesLogTests {
    private func transferReplies(_ link: Link) async throws -> [Transfer] {
        let frames = try await glasses.frames(on: 17, link: link)
        #expect(frames.allSatisfy { !$0.needsAck })
        return try frames.map { try Transfer(decoding: $0.payload) }
    }

    @Test func anUnsendableRangeRequestFailsBeforeTheRetryDeadline() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.collectGlassesLogs()
        try await prepared(id: id)
        await runtime.blockLogSend()
        await runtime.acceptLogTransfer(.offer(file), on: .ble)
        #expect(await runtime.state.glassesLogs == .failed("Couldn’t start the diagnostic download."))
        #expect(await runtime.logWindow == nil)
    }

    @Test func duplicateChunksDoNotChangeTheRouteOrRequestTheNextRangeTwice() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.handle(.accessory(glasses.id, .connected("test")))
        await runtime.collectGlassesLogs()
        try await offer(file)
        try await prepared(id: id)
        let first = Transfer.Chunk(id: id, number: 0, offset: 0, size: 4096)
        let last = Transfer.Chunk(id: id, number: 0, offset: 4096, size: 4)
        let firstPacket = try Transfer.data(first, content.prefix(4096)).encoded()
        let alarm = try #require(await runtime.logAlarm)
        try await glasses.receive(17, firstPacket)
        #expect(await runtime.logAlarm == alarm)
        let window = try #require(await runtime.logWindow)
        await runtime.checkLogProgress(window.id, at: alarm)
        #expect(await runtime.logAlarm == window.expires.advanced(by: .seconds(-115)))
        #expect(try await transferReplies(.ble) == [.ack(id), .request(first), .request(last)])
        try await glasses.receive(17, firstPacket, on: .mfi)
        #expect(try await transferReplies(.mfi).isEmpty)
        await runtime.handle(.accessory(glasses.id, .notFound))
        #expect(try await transferReplies(.ble).isEmpty)
        #expect(await runtime.state.glassesLogs == .receiving(4096, 4100))
        try await glasses.receive(17, Transfer.data(last, content.suffix(4)).encoded())
        #expect(try await transferReplies(.ble) == [.done(id, error: nil)])
    }

    @Test func aCorruptResponseOnlyRetriesTheCurrentDiagnosticRange() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.collectGlassesLogs()
        try await prepared(id: id)
        try await offer(file)
        let first = Transfer.Chunk(id: id, number: 0, offset: 0, size: 4096)
        let last = Transfer.Chunk(id: id, number: 0, offset: 4096, size: 4)
        try await glasses.receive(17, Transfer.data(first, content.prefix(4096)).encoded())
        _ = try await transferReplies(.ble)
        let payload = try Transfer.data(last, content.suffix(4)).encoded()
        var broken = try Frame(number: 8, bus: 17, payload: payload).encode()
        broken[broken.endIndex - 1] ^= 1
        await runtime.handle(.input(glasses.id, .bytes(.ble, broken)))
        #expect(try await transferReplies(.ble).isEmpty)
        let window = try #require(await runtime.logWindow)
        await runtime.checkLogProgress(window.id, at: window.expires.advanced(by: .seconds(-116)))
        #expect(try await transferReplies(.ble).isEmpty)
        await runtime.checkLogProgress(window.id, at: window.expires.advanced(by: .seconds(-115)))
        #expect(try await transferReplies(.ble) == [.request(last)])
        #expect(await runtime.state.glassesLogs == .receiving(4096, 4100))
        try await glasses.receive(17, payload)
        #expect(try await transferReplies(.ble) == [.done(id, error: nil)])
    }

    @Test func aStallOnlyRetriesThreeTimesAndExpiresWithoutRecompressingOrExtendingTheDeadline() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.collectGlassesLogs()
        try await offer(file)
        try await prepared(id: id)
        _ = try await transferReplies(.ble)
        let first = Transfer.Chunk(id: id, number: 0, offset: 0, size: 4096)
        let window = try #require(await runtime.logWindow)
        for remaining in [115, 85, 55] {
            await runtime.checkLogProgress(window.id, at: window.expires.advanced(by: .seconds(-remaining)))
            #expect(try await transferReplies(.ble) == [.request(first)])
        }
        await runtime.checkLogProgress(window.id, at: window.expires.advanced(by: .seconds(-1)))
        #expect(try await transferReplies(.ble).isEmpty)
        #expect(await runtime.logWindow?.expires == window.expires)
        await runtime.checkLogProgress(window.id, at: window.expires)
        #expect(try await transferReplies(.ble) == [.cancel(id, "cancelled")])
        #expect(await !runtime.state.glassesLogs.isBusy)
        #expect(await runtime.state.connection.ready)
        await runtime.collectGlassesLogs()
        await runtime.checkLogProgress(window.id, at: window.expires.advanced(by: .seconds(200)))
        #expect(await runtime.state.glassesLogs == .preparing)
        await runtime.cancelGlassesLogs()
    }

    @Test func wakingLateRetriesOnceInsteadOfReplayingEveryTimer() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.collectGlassesLogs()
        try await offer(file)
        try await prepared(id: id)
        _ = try await transferReplies(.ble)
        let window = try #require(await runtime.logWindow)
        await runtime.checkLogProgress(window.id, at: window.expires.advanced(by: .seconds(-9)))
        await runtime.checkLogProgress(window.id, at: window.expires.advanced(by: .seconds(-8)))
        #expect(try await transferReplies(.ble) == [.request(.init(id: id, number: 0, offset: 0, size: 4096))])
        await runtime.cancelGlassesLogs()
    }

    @Test func accessoryLossRetriesOnlyTheMissingDiagnosticRangeOverBLE() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.handle(.accessory(glasses.id, .connected("test")))
        await runtime.collectGlassesLogs()
        try await glasses.receive(17, Transfer.offer(file).encoded(), on: .mfi)
        try await prepared(id: id)
        let first = Transfer.Chunk(id: id, number: 0, offset: 0, size: 4096)
        let last = Transfer.Chunk(id: id, number: 0, offset: 4096, size: 4)
        #expect(try await transferReplies(.mfi) == [.ack(id), .request(first)])
        try await glasses.receive(17, Transfer.data(first, content.prefix(4096)).encoded(), on: .mfi)
        #expect(try await transferReplies(.mfi) == [.request(last)])
        await runtime.handle(.accessory(glasses.id, .notFound))
        #expect(await runtime.state.glassesLogs == .receiving(4096, 4100))
        #expect(try await transferReplies(.ble) == [.request(last)])
        try await glasses.receive(17, Transfer.data(last, content.suffix(4)).encoded())
        #expect(try await transferReplies(.ble) == [.done(id, error: nil)])
        #expect(await runtime.state.connection.ready)
    }

    @Test func aDownloadStaysOnItsOwnLinkWhenAnAccessoryGoesAway() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.handle(.accessory(glasses.id, .connected("test")))
        await runtime.collectGlassesLogs()
        try await prepared(id: id)
        try await offer(file)
        _ = try await transferReplies(.ble)
        await runtime.handle(.accessory(glasses.id, .notFound))
        #expect(try await transferReplies(.ble).isEmpty)
        await runtime.cancelGlassesLogs()
        #expect(try await transferReplies(.ble) == [.cancel(id, "cancelled")])
    }

    @Test func cancellationFollowsTheFileOfferEvenWhenTheStatusArrivedOnBLE() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.handle(.accessory(glasses.id, .connected("test")))
        await runtime.collectGlassesLogs()
        try await prepared(id: id)
        try await glasses.receive(17, Transfer.offer(file).encoded(), on: .mfi)
        _ = try await transferReplies(.mfi)
        await runtime.cancelGlassesLogs()
        #expect(try await transferReplies(.mfi) == [.cancel(id, "cancelled")])
        await runtime.handle(.accessory(glasses.id, .notFound))
        #expect(try await transferReplies(.ble).isEmpty)
    }

    @Test func losingAnAccessoryBeforeTheFileIsReadyUsesBLEForTheFirstRequest() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.handle(.accessory(glasses.id, .connected("test")))
        await runtime.collectGlassesLogs()
        try await glasses.receive(17, Transfer.offer(file).encoded(), on: .mfi)
        await runtime.handle(.accessory(glasses.id, .notFound))
        #expect(try await transferReplies(.ble).isEmpty)
        try await prepared(id: id)
        let first = Transfer.Chunk(id: id, number: 0, offset: 0, size: 4096)
        #expect(try await transferReplies(.ble) == [.ack(id), .request(first)])
        await runtime.cancelGlassesLogs()
    }

    enum Change: CaseIterable { case allowControl, revokeControl, pauseLogs, rePair, clearLogs, forget, enableLate }

    @Test(.timeLimit(.minutes(1)), arguments: Change.allCases)
    func onlyContinuousPermissionForTheSameMacIncludesTheDownload(_ change: Change) async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        let (stream, writer) = AsyncStream<RelayInput>.makeStream()
        await runtime.captureRelayInputs(writer)
        let key = Data(0..<32)
        var settings = try RelaySettings(
            key: key, control: change == .revokeControl, logs: change != .enableLate)
        await runtime.applyMac(settings)
        let old = await runtime.macGeneration
        let body = Data("Boot OK\npassword=\nfixture\n".utf8)
        let data = LogArchiveTests().tar("ap.log", body)
        let report = Transfer.Info(id: id, name: "data", size: UInt64(data.count), md5: data.fileChecksum, bus: 11)
        await runtime.collectGlassesLogs()
        try await offer(report)
        try await prepared(id: id)
        switch change {
        case .allowControl, .revokeControl:
            settings.control.toggle()
            await runtime.applyMac(settings)
        case .pauseLogs:
            await runtime.applyMac(try RelaySettings(key: key, control: false, logs: false))
            await runtime.applyMac(settings)
        case .clearLogs:
            await runtime.clearAllLogs()
        case .forget:
            await runtime.applyMac(nil)
            await runtime.applyMac(settings)
        case .rePair:
            settings = try RelaySettings(key: Data(1...32), control: false, logs: true)
            await runtime.applyMac(settings)
        case .enableLate:
            settings.logs = true
            await runtime.applyMac(settings)
        }
        let sendResult = await runtime.performRemoteSend(
            id: UUID(), link: .ble, bytes: Data([1, 2, 3]), expectedGeneration: old)
        if change == .clearLogs {
            guard case .error(.disabled, _, _) = sendResult.result else {
                Issue.record("Expected disabled, got \(sendResult)")
                return
            }
        } else {
            guard case .error(.stale, _, _) = sendResult.result else {
                Issue.record("Expected stale, got \(sendResult)")
                return
            }
        }
        let end = Transfer.Chunk(id: id, number: 1, offset: 0, size: UInt32(data.count))
        try await glasses.receive(17, Transfer.data(end, data).encoded())
        for await state in await runtime.updates() where !state.glassesLogs.isBusy {
            #expect(state.glassesLogs == .verified(bytes: data.count, included: 1, excluded: 0))
            break
        }
        writer.finish()
        var downloaded: [TraceRecord] = []
        for await item in stream {
            if case .deviceLogs(let records) = item { downloaded += records }
        }
        if change == .allowControl || change == .revokeControl {
            #expect(downloaded.map(\.kind) == [.deviceLog])
            #expect(downloaded.compactMap(\.bytes) == [body])
        } else {
            #expect(downloaded.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func verifiedDataIsInspectedWithoutDependingOnTheMacOrAView() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        let data = LogArchiveTests().tar("ap.log", Data("Boot OK\naccessToken=abc\n".utf8))
        let report = Transfer.Info(id: id, name: "data", size: UInt64(data.count), md5: data.fileChecksum, bus: 11)
        await runtime.collectGlassesLogs()
        try await offer(report)
        try await prepared(id: id)
        let end = Transfer.Chunk(id: id, number: 1, offset: 0, size: UInt32(data.count))
        try await glasses.receive(17, Transfer.data(end, data).encoded())
        let replies = try await glasses.frames(on: 17)
        #expect(replies.map(\.needsAck) == [false, false, false])
        let states = await runtime.updates()
        for await state in states where !state.glassesLogs.isBusy {
            #expect(state.glassesLogs == .verified(bytes: data.count, included: 1, excluded: 0))
            #expect(!state.mac.enabled)
            #expect(!state.diagnostics.contains { $0.message.contains("abc") })
            break
        }
    }

    @Test func cancellingTheDownloadOnlyUsesTheTransferProtocol() async throws {
        try await glasses.connect()
        await glasses.runtime.collectGlassesLogs()
        try await prepared(id: id)
        try await offer(file)
        await glasses.runtime.cancelGlassesLogs()
        let frames = try await glasses.frames(on: 17)
        #expect(frames.map(\.needsAck) == [false, false, false])
        #expect(await glasses.runtime.state.glassesLogs == .idle)
    }

    let glasses = ConnectedGlasses()
    let content = Data(repeating: 0x4d, count: 4100)
    let id = "a0b20ca"
    var file: Transfer.Info {
        .init(id: id, name: "device.log", size: UInt64(content.count), md5: content.fileChecksum, bus: 11)
    }

    func offer(_ value: Transfer.Info, on bus: UInt8 = 17) async throws {
        try await glasses.receive(bus, Transfer.offer(value).encoded())
    }

    func prepared(value: Int = 0, id: String) async throws {
        let reply = try Message.command(17, "start_log_task_ack", value: value, data: id)
        try await glasses.receive(11, reply.encoded)
    }

    @Test(arguments: [false, true])
    func compressionAndFileInfoMayArriveInEitherOrder(earlyOffer: Bool) async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.collectGlassesLogs()
        try await prepared(value: 1, id: "")
        #expect(await runtime.state.glassesLogs == .preparing)
        if earlyOffer { try await offer(file) }
        #expect(await runtime.state.glassesLogs == .preparing)
        try await prepared(id: " \(id)\n")
        if !earlyOffer { try await offer(file) }
        #expect(await runtime.state.glassesLogs == .receiving(0, 4100))

        let spec = Transfer.Chunk(id: id, number: 0, offset: 0, size: 4096)
        let data = try Transfer.data(spec, content.prefix(4096)).encoded()
        try await glasses.receive(18, data)
        #expect(await runtime.state.glassesLogs == .receiving(0, 4100))
        try await glasses.receive(17, data)
        #expect(await runtime.state.glassesLogs == .receiving(4096, 4100))
        try await glasses.receive(17, data)
        #expect(await runtime.state.glassesLogs == .receiving(4096, 4100))
        await runtime.cancelGlassesLogs()
        #expect(await runtime.state.glassesLogs == .idle)
        try await prepared(id: id)
        try await offer(file)
        #expect(await runtime.state.glassesLogs == .idle)
    }

    @Test func unrelatedOffersAreIgnoredAndChecksumFailureIsVisible() async throws {
        try await glasses.connect()
        try await offer(file)
        let runtime = glasses.runtime
        #expect(await runtime.state.glassesLogs == .idle)
        await runtime.collectGlassesLogs()
        try await prepared(id: id)
        let other = Transfer.Info(id: "another", name: "x", size: 4, md5: content.fileChecksum, bus: 11)
        try await offer(other)
        try await offer(file, on: 18)
        #expect(await runtime.state.glassesLogs == .preparing)
        let invalid = Transfer.Info(id: id, name: "x", size: 4, md5: content.fileChecksum, bus: 11)
        try await offer(invalid)
        let part = Transfer.Chunk(id: id, number: 0, offset: 0, size: 4)
        try await glasses.receive(17, Transfer.data(part, Data(0...3)).encoded())
        guard case .failed(let message) = await runtime.state.glassesLogs else {
            Issue.record("Invalid file was accepted")
            return
        }
        #expect(message.lowercased().contains("checksum"))
        #expect(await runtime.state.connection.ready)
    }

    @Test func preparationErrorsAndDisconnectEndTheJobButDoNotRestartIt() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        for code in [0, 2, 3, 4, 9] {
            await runtime.collectGlassesLogs()
            try await prepared(value: code, id: " ")
            guard case .failed = await runtime.state.glassesLogs else {
                Issue.record("No error for status \(code)")
                return
            }
        }
        await runtime.collectGlassesLogs()
        await runtime.handle(.closed(glasses.id, "Lost connection"))
        guard case .failed = await runtime.state.glassesLogs else {
            Issue.record("No error for disconnect")
            return
        }
    }
}

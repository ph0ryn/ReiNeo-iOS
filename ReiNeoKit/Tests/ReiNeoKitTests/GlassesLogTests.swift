import Foundation
import Testing

@testable import ReiNeoKit

struct GlassesLogTests {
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
            #expect(state.glassesLogs == .verified(bytes: data.count, included: 1, excluded: 1))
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

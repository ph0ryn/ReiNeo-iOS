import Foundation
import Testing

@testable import ReiNeoKit

struct LauncherShortcutsTests {
    @Test func listOnlyAfterHelloAndReadyAndOnlyForTheCurrentRequest() async throws {
        let glasses = ConnectedGlasses()
        let runtime = glasses.runtime
        await runtime.readLauncherShortcuts()
        #expect(await runtime.state.launcherShortcuts == .idle)
        try await glasses.connect()
        #expect(try await glasses.frames(on: 26).isEmpty)
        await runtime.readLauncherShortcuts()
        await runtime.readLauncherShortcuts()
        let hello = try await request(1, from: glasses)
        #expect(hello.body == SLPLauncher.hello)
        let response = SLPRecord(
            kind: .response, lane: .control, opcode: 1, request: hello.request + 1, body: helloReply)
        try await glasses.receive(26, response.encoded())
        try await glasses.receive(26, hello.encoded())
        let parts = try reply(hello, body: helloReply).split(maximum: 256, identity: 17)
        try await glasses.receive(26, parts[1].encoded())
        try await glasses.receive(26, parts[1].encoded())
        #expect(try await glasses.frames(on: 26).isEmpty)
        try await glasses.receive(26, parts[0].encoded())
        let ready = try await request(2, from: glasses)
        #expect(ready.body.isEmpty && ready.request != hello.request)
        try await glasses.receive(26, reply(ready).encoded())
        let list = try await request(0x0805, from: glasses)
        #expect(list.body.isEmpty && list.request != ready.request)
        let item = packet(["test.id", "Train", "", ""])
        var other = reply(list, body: item)
        other.scope = 42
        try await glasses.receive(26, other.encoded())
        #expect(await runtime.state.launcherShortcuts == .reading)
        try await glasses.receive(26, reply(list, body: item).encoded())
        try await glasses.receive(26, reply(list, body: packet([])).encoded())
        #expect(
            await runtime.state.launcherShortcuts == .available([LauncherShortcut(id: "test.id", name: "Train")]))
        #expect(await runtime.state.lastLauncherRequest == nil)
        #expect(try await glasses.frames(on: 26).isEmpty)
        await runtime.handle(.closed(glasses.id, "Ended"))
        #expect(await runtime.state.launcherShortcuts == .idle)
    }

    @Test func rejectedOrBrokenNegotiationNeverAdvancesToReady() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        for code: UInt32 in [13, 0] {
            await glasses.runtime.readLauncherShortcuts()
            let hello = try await request(1, from: glasses)
            var invalid = reply(hello, body: Data())
            invalid.status = code
            try await glasses.receive(26, invalid.encoded())
            guard case .failed = await glasses.runtime.state.launcherShortcuts else {
                Issue.record("A rejected handshake must allow a retry")
                return
            }
            #expect(try await glasses.frames(on: 26).isEmpty)
        }
    }

    @Test func cancelledReadAndOversizedMessageAreTerminalAndRetryable() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        for kind: SLPRecord.Kind in [.cancel, .response] {
            await glasses.runtime.readLauncherShortcuts()
            let hello = try await request(1, from: glasses)
            let invalid = SLPRecord(
                kind: kind, lane: .control, opcode: 1, request: hello.request,
                body: kind == .response ? helloReply : Data())
            try await glasses.receive(26, invalid.encoded())
            guard case .failed = await glasses.runtime.state.launcherShortcuts else {
                Issue.record("A cancellation or a record larger than 256 bytes must terminate the read")
                return
            }
            #expect(try await glasses.frames(on: 26).isEmpty)
        }
    }

    @Test func pingDuringAListingEchoesOnlyTheRequestAndDoesNotAdvanceTheList() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        let ping = SLPRecord(kind: .request, lane: .control, opcode: 4, request: 54)
        try await g.receive(26, ping.encoded())
        #expect(try await g.frames(on: 26).isEmpty)
        await g.runtime.readLauncherShortcuts()
        let hello = try await request(1, from: g)
        for part in try reply(hello, body: helloReply).split(maximum: 256, identity: 12) {
            try await g.receive(26, part.encoded())
        }
        let ready = try await request(2, from: g)
        try await g.receive(26, ping.encoded())
        #expect(try await g.frames(on: 26).isEmpty)
        try await g.receive(26, reply(ready).encoded())
        let list = try await request(0x0805, from: g)
        var malformed = ping
        malformed.body = Data([0])
        try await g.receive(26, malformed.encoded())
        malformed = ping
        malformed.session = 41
        try await g.receive(26, malformed.encoded())
        try await g.receive(26, reply(ping).encoded())
        try await g.receive(26, ping.encoded())
        #expect(try await g.frames(on: 26).map(\.payload) == [reply(ping).encoded()])
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        try await g.receive(26, ping.encoded(), on: .mfi)
        #expect(try await g.frames(on: 26, link: .mfi).map(\.payload) == [reply(ping).encoded()])
        #expect(await g.runtime.state.launcherShortcuts == .reading)
        try await g.receive(26, reply(list, body: Data(count: 4)).encoded())
        #expect(await g.runtime.state.launcherShortcuts == .available([]))
        try await g.receive(26, ping.encoded())
        #expect(try await g.frames(on: 26).isEmpty)
    }

    @Test func aSlowReadKeepsItsOwnRequestNumberAndDeadlineWhenThePhonePings() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.readLauncherShortcuts()
        let hello = try await request(1, from: g)
        for part in try reply(hello, body: helloReply).split(maximum: 256, identity: 12) {
            try await g.receive(26, part.encoded())
        }
        let ready = try await request(2, from: g)
        try await g.receive(26, reply(ready).encoded())
        let list = try await request(0x0805, from: g)
        let deadline = ContinuousClock.now + .seconds(4)
        var frames: [Frame] = []
        while frames.isEmpty {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(50))
            frames = try await g.frames(on: 26)
        }
        let ping = try SLPRecord(decoding: #require(frames.first).payload)
        #expect(ping.opcode == 4 && ping.kind == .request && ping.lane == .control)
        #expect(ping.request == list.request + 1)
        #expect(ping.body.isEmpty)
        try await g.receive(26, reply(ping).encoded())
        #expect(await g.runtime.state.launcherShortcuts == .reading)
        await g.runtime.expireShortcutRead(ping.request)
        #expect(await g.runtime.state.launcherShortcuts == .reading)
        try await g.receive(26, reply(list, body: Data(count: 4)).encoded())
        #expect(await g.runtime.state.launcherShortcuts == .available([]))
        await g.runtime.readLauncherShortcuts()
        let next = try await request(1, from: g)
        #expect(next.request == ping.request + 1)
    }

    @Test func sharedControlEventsCannotCompleteAnEmptyList() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        await glasses.runtime.readLauncherShortcuts()
        let hello = try await request(1, from: glasses)
        for part in try reply(hello, body: helloReply).split(maximum: 256, identity: 12) {
            try await glasses.receive(26, part.encoded())
        }
        let ready = try await request(2, from: glasses)
        try await glasses.receive(26, reply(ready).encoded())
        let list = try await request(0x0805, from: glasses)
        let credit = SLPRecord(kind: .event, lane: .control, opcode: 3, request: 0, body: Data(count: 16))
        try await glasses.receive(26, credit.encoded())
        #expect(await glasses.runtime.state.launcherShortcuts == .reading)
        try await glasses.receive(26, reply(list, body: Data(count: 4)).encoded())
        #expect(await glasses.runtime.state.launcherShortcuts == .available([]))
    }

    @Test func disconnectIgnoresLateRepliesAndAllowsANewRead() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        await glasses.runtime.readLauncherShortcuts()
        let old = try await request(1, from: glasses)
        await glasses.runtime.handle(.closed(glasses.id, "Ended"))
        #expect(await glasses.runtime.state.launcherShortcuts == .idle)
        try await glasses.connect()
        await glasses.runtime.readLauncherShortcuts()
        let current = try await request(1, from: glasses)
        #expect(current.request != old.request)
        try await glasses.receive(26, reply(old).encoded())
        #expect(await glasses.runtime.state.launcherShortcuts == .reading)
        #expect(try await glasses.frames(on: 26).isEmpty)
    }

    @Test func expiredReadCanBeRetriedAndCannotTimeOutTheNextRead() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        await glasses.runtime.readLauncherShortcuts()
        let first = try await request(1, from: glasses)
        await glasses.runtime.expireShortcutRead(first.request)
        guard case .failed = await glasses.runtime.state.launcherShortcuts else {
            Issue.record("Expired reads must end")
            return
        }
        await glasses.runtime.readLauncherShortcuts()
        _ = try await request(1, from: glasses)
        await glasses.runtime.expireShortcutRead(first.request)
        #expect(await glasses.runtime.state.launcherShortcuts == .reading)
    }

    private func request(_ opcode: UInt16, from glasses: ConnectedGlasses) async throws -> SLPRecord {
        let frames = try await glasses.frames(on: 26)
        try #require(frames.count == 1)
        let record = try SLPRecord(decoding: frames[0].payload)
        try #require(record.kind == .request && record.opcode == opcode)
        #expect(record.lane == .control && record.scope == 0 && record.session == 0)
        #expect(record.request != 0 && record.fragment == nil)
        return record
    }

    private func reply(_ request: SLPRecord, body: Data = Data()) -> SLPRecord {
        SLPRecord(kind: .response, lane: .control, opcode: request.opcode, request: request.request, body: body)
    }

    @Test func helloFitsTheBootstrapLimitAndOffersOnlyTheLauncherAndMandatoryCapabilities() throws {
        let hello = SLPLauncher.hello
        #expect(hello.count + 32 == 182)
        #expect(hello.prefix(8) == Data([3, 0, 1, 1, 0, 1, 10, 0]))
        #expect(hello.suffix(2) == Data([1, 1]))
        let limits = try SLPLauncher.limits(helloReply)
        #expect(limits.recordSize == 4096)
        #expect(limits.pingInterval == .seconds(2))
        #expect(limits.timeout == .seconds(6))
        var withoutRendering = Data(helloReply.prefix(150))
        withoutRendering[5] = 1
        #expect(try SLPLauncher.limits(withoutRendering).recordSize == 4096)
    }

    @Test func aShorterServiceTimeoutIsRespectedWithoutSpeedingUpThePhone() throws {
        var reply = helloReply
        var times = Data()
        times.appendLE(UInt32(10))
        times.appendLE(UInt32(1100))
        reply.replaceSubrange(12..<20, with: times)
        let limits = try SLPLauncher.limits(reply)
        #expect(limits.pingInterval == .seconds(2))
        #expect(limits.timeout == .milliseconds(1100))
    }

    @Test func invalidHelloDoesNotAuthorizeListing() {
        for (offset, value): (Int, UInt8) in [
            (0, 2), (2, 1), (3, 2), (4, 1), (5, 2), (6, 255), (9, 0), (14, 1),
            (20, 2), (26, 0), (30, 0), (68, 2), (70, 1), (124, 11), (126, 2), (149, 2),
        ] {
            var bytes = helloReply
            bytes[offset] = value
            #expect(throws: WireError.self) { try SLPLauncher.limits(bytes) }
        }
        for size in [0, 19, 67, 146, 148, 150, 211, 229] {
            #expect(throws: WireError.self) { try SLPLauncher.limits(helloReply.prefix(size)) }
        }
    }

    // Strix OS 1.0.8.22 returned 212 + 18 bytes, with an optional render profile.
    private var helloReply: Data {
        var body = Data([3, 0, 2, 1, 2, 3, 10, 0])
        for value: UInt32 in [4096, 2000, 6000] { body.appendLE(value) }
        for lane: UInt32 in 0...2 {
            body.appendLE(lane)
            body.appendLE(UInt32(131_072) << lane)
            body.appendLE(UInt64(262_144) << lane)
        }
        for value: UInt16 in [
            1, 2, 1, 0, 2, 2, 1, 0, 3, 2, 1, 0, 4, 1, 1, 0, 5, 2, 1, 0, 8, 2, 1, 0, 9, 1, 1, 0, 12, 3, 0, 0, 16, 5,
            1, 0, 17, 1, 1, 0,
            257, 8, 1, 1, 2, 1, 3, 1, 4, 1, 5, 1, 8, 1, 9, 1, 10, 1,
            4, 2, 2, 2, 0, 2, 0, 2, 0, 2, 4, 1, 0, 2, 0, 3, 0, 4, 0, 6, 257, 1, 257,
        ] { body.appendLE(value) }
        return body
    }

    @Test func entriesHaveFourUTF8FieldsPerShortcut() throws {
        let list = packet(["org.test.example", "Train 🚃", "火车", "火車", "org.test.b", "", "天气", "天氣"])
        let decoded = try SLPLauncher.shortcuts(list)
        #expect(decoded.map(\.id) == ["org.test.example", "org.test.b"])
        #expect(decoded.map(\.name) == ["Train 🚃", "天气"])
        #expect(try SLPLauncher.shortcuts(Data(repeating: 0, count: 4)).isEmpty)
    }

    @Test func rejectsInvalidListsInsteadOfReportingThemAsEmpty() {
        let item = ["org.test", "One", "", ""]
        let list = packet(item)
        for data in [
            Data([129, 0, 0, 0]), Data([1, 0, 0, 0, 255, 255, 255, 255]),
            packet(["", "Name", "", ""]), list.dropLast(), list + [0], packet(item + item),
            list.prefix(8) + [0xff] + list.dropFirst(9),
        ] {
            #expect(throws: WireError.self) { try SLPLauncher.shortcuts(data) }
        }
    }

    private func packet(_ values: [String]) -> Data {
        var body = Data()
        body.appendLE(UInt32(values.count / 4))
        for value in values {
            body.appendLE(UInt32(value.utf8.count))
            body.append(contentsOf: value.utf8)
        }
        return body
    }
}

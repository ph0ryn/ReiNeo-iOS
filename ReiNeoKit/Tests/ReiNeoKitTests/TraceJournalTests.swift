import Foundation
import Testing

@testable import ReiNeoKit

struct TraceJournalTests {
    @Test func pendingAndSentBytesAreDisjointAfterDuplicateReceiptsReopenAndDelete() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let a = TraceRecord(id: UUID(), time: .now, connection: nil, kind: .diagnostic, text: "Pending")
        let b = TraceRecord(
            id: UUID(), time: .now, connection: nil, kind: .received, link: .mfi,
            bytes: Data(repeating: 3, count: 4096))
        let aBytes = Int64(try JSONEncoder().encode(a).count)
        let bBytes = Int64(try JSONEncoder().encode(b).count)
        do {
            let journal = try TraceJournal(file: path)
            try journal.append([a, b])
            #expect(try journal.statistics().pendingBytes == aBytes + bBytes)
            try journal.acknowledge([b.id, b.id, UUID()])
            #expect(try journal.statistics().sentBytes == bBytes)
            #expect(try journal.statistics().pendingBytes == aBytes)
        }
        let reopened = try TraceJournal(file: path)
        #expect(try reopened.statistics().sentBytes == bBytes)
        #expect(try reopened.statistics().pendingBytes == aBytes)
        try reopened.clearSent()
        #expect(try reopened.statistics().sentBytes == 0)
        #expect(try reopened.statistics().pendingBytes == aBytes)
        #expect(try reopened.pending(limit: 2) == [a])
    }

    @Test func countersFollowOnlyCommittedRecordsAndNewReceipts() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try TraceJournal(file: path)
        #expect(try journal.statistics() == LogStatistics())
        let one = TraceRecord(id: UUID(), time: .now, connection: nil, kind: .omitted, text: "No content")
        let two = TraceRecord(id: UUID(), time: .now, connection: nil, kind: .diagnostic, text: "Available")
        try journal.append([one])
        #expect(throws: (any Error).self) { try journal.append([two, one]) }
        #expect(try journal.statistics().pending == 1)
        try journal.append([two])
        try journal.acknowledge([one.id, UUID(), one.id])
        try journal.acknowledge([one.id])
        let stats = try journal.statistics()
        #expect(stats.pending == 1 && stats.sent == 1 && stats.omitted == 1)
        try journal.clearSent()
        let cleaned = try journal.statistics()
        #expect(cleaned.pending == 1 && cleaned.sent == 0 && cleaned.omitted == 0)
        #expect(try cleaned.bytes == JSONEncoder().encode(two).count)
    }

    #if os(macOS)
    @Test func archiveFramesJoinCallbacksAndKeepBodiesOutOfTheSummary() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try MacArchive(file: path)
        let connection = UUID()
        var stream = TraceCapture(connection: connection, link: .mfi, direction: .received)
        let event = Message(type: 14, text: "Private words", data: Data([7, 8]))
        let a = Frame(number: 31, bus: 19, payload: event.encoded, needsAck: true)
        let b = Frame(number: 8, bus: 16, payload: TLV(0x18, [1, 2]).encoded)
        let bytes = try a.encode()
        let time = Date(timeIntervalSince1970: 4)
        #expect(stream.append(bytes.prefix(4), time: time).isEmpty)
        for part in try stream.append(bytes.dropFirst(4) + b.encode(), time: time.addingTimeInterval(1)) {
            try archive.receive(part)
            try archive.receive(part)
        }
        var outgoing = TraceCapture(connection: connection, link: .mfi, direction: .written)
        let ack = try #require(a.acknowledgment).encode()
        for item in outgoing.append(ack) { try archive.receive(item) }
        let tunnel = try Frame(number: 9, bus: 28, payload: Muse.data(1, 1, Data([1])).encoded()).encode()
        for item in stream.append(tunnel) { try archive.receive(item) }
        var frames: [TraceFrame] = []
        try archive.enumerateFrames { frames.append($0) }
        #expect(frames.map(\.sequence) == [31, 8, 31, 9])
        #expect(frames.map(\.result) == [.verified, .verified, .verified, .omitted])
        #expect(frames.map(\.kind) == [.received, .received, .written, .omitted])
        #expect(frames.map(\.acknowledgment) == [false, false, true, false])
        let first = try #require(frames.first)
        #expect(first.needsAck == true && first.messageType == 14)
        #expect(first.time == time && first.endTime == time.addingTimeInterval(1))
        #expect(first.fragments == 2 && first.size == bytes.count)
        #expect(first.link == .mfi && first.connection == connection)
        let json = String(decoding: try JSONEncoder().encode(frames), as: UTF8.self)
        #expect(!json.contains("Private") && !json.contains("bytes") && !json.contains("text"))
        var selected: [TraceFrame] = []
        try archive.enumerateFrames(bus: 19) { selected.append($0) }
        #expect(selected.map(\.frame) == [frames[0].frame, frames[2].frame])
    }

    @Test func aPartialTailAndACorruptFrameAreNeverReportedAsVerified() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try MacArchive(file: path)
        var capture = TraceCapture(connection: UUID(), link: .ble, direction: .written)
        let bytes = try Frame(number: 2, bus: 6, payload: CapabilityPacket.query.encoded()).encode()
        var corrupt = try #require(capture.append(bytes).first)
        corrupt.bytes?[5] ^= 1
        try archive.receive(corrupt)
        #expect(capture.append(bytes.prefix(7)).isEmpty)
        let partial = try #require(capture.append(bytes.dropFirst(7)).first)
        try archive.receive(partial)
        var frames: [TraceFrame] = []
        try archive.enumerateFrames { frames.append($0) }
        #expect(frames.map(\.result) == [.invalid, .incomplete])
        #expect(frames.allSatisfy { $0.messageType == nil && $0.needsAck == nil })
    }

    @Test func aLostReceiptDoesNotDuplicateTheMacArchive() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = TraceRecord(id: UUID(), time: .now, connection: nil, kind: .diagnostic, text: "Connected")
        let archive = try MacArchive(file: path)
        try archive.receive(first)
        try archive.receive(first)
        var all: [TraceRecord] = []
        try archive.enumerate { all.append($0) }
        #expect(all == [first])
        var changed = first
        changed.text = "Different"
        #expect(throws: (any Error).self) { try archive.receive(changed) }
    }
    #endif
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    var path: URL { root.appending(path: "mac.sqlite") }
    @Test func crashRecoveryAndDeletionHonorExplicitReceipts() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = TraceRecord(
            id: UUID(), time: .now, connection: UUID(), kind: .received, link: .ble,
            bytes: Data(repeating: 0xaa, count: 100))
        let second = TraceRecord(
            id: UUID(), time: .now, connection: first.connection, kind: .diagnostic, text: "Ready")
        let missing = TraceRecord(
            id: UUID(), time: .now, connection: first.connection, kind: .omitted, text: "Incomplete frame", size: 65)
        do {
            let journal = try TraceJournal(file: path)
            try journal.append([first, second, missing])
            try journal.acknowledge([UUID()])
            #expect(try journal.pending(limit: 2) == [first, second])
            try journal.acknowledge([second.id])
            #expect(try journal.statistics().sent == 1)
            #expect(try journal.statistics().omitted == 1)
        }
        let reopened = try TraceJournal(file: path)
        #expect(try reopened.pending(limit: 20) == [first, missing])
        try reopened.clearSent()
        #expect(try reopened.pending(limit: 20) == [first, missing])
        let totals = try reopened.statistics()
        #expect(totals.sent == 0 && totals.pending == 2)
        try reopened.acknowledge([first.id, missing.id])
        #expect(try reopened.pending(limit: 20).isEmpty)
        try reopened.clearSent()
        #expect(try reopened.statistics().bytes == 0)
    }

    @Test func appendIsAtomicAndAnUnreadableStoreIsNotAnEmptyQueue() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = TraceRecord(id: UUID(), time: .now, connection: nil, kind: .diagnostic, text: "Test")
        let journal = try TraceJournal(file: path)
        #expect(throws: (any Error).self) { try journal.append([sample, sample]) }
        #expect(try journal.pending(limit: 20).isEmpty)
        let bad = root.appending(path: "corrupt")
        try Data(repeating: 0xdd, count: 2048).write(to: bad)
        #expect(throws: (any Error).self) { try TraceJournal(file: bad) }
    }
}

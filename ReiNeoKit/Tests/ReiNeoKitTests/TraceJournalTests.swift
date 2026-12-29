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
            id: UUID(), time: .now, connection: first.connection, kind: .omitted, text: "Authentication", size: 65)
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

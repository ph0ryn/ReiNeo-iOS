import Foundation
import Testing

@testable import ReiNeoKit

struct TraceJournalTests {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    var path: URL { root.appending(path: "mac-link-v2.sqlite") }

    @Test func cursorPaginationIsIdempotentAndSurvivesReopen() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let a = TraceRecord(id: UUID(), time: Date(timeIntervalSince1970: 1_700_000_001), connection: nil, kind: .diagnostic, text: "One")
        let b = TraceRecord(
            id: UUID(), time: Date(timeIntervalSince1970: 1_700_000_002), connection: nil, kind: .received, link: .mfi,
            bytes: Data(repeating: 3, count: 512))
        let c = TraceRecord(id: UUID(), time: Date(timeIntervalSince1970: 1_700_000_003), connection: nil, kind: .omitted, text: "Excluded")

        let generation: UUID
        do {
            let journal = try TraceJournal(file: path)
            guard case .page(let initial) = try journal.read(after: .now) else {
                Issue.record("Expected initial cursor")
                return
            }
            generation = initial.generation
            try journal.append([a, b, c])
            let stats = try journal.statistics()
            #expect(stats.count == 3 && stats.omitted == 1 && stats.bytes > 0)
        }

        let reopened = try TraceJournal(file: path)

        // First page of 2 records
        guard case .page(let p1) = try reopened.read(after: .oldest, limit: 2) else {
            Issue.record("Expected first page")
            return
        }
        #expect(p1.records.map(\.record) == [a, b])
        #expect(p1.hasMore)
        #expect(p1.next == LogCursor(generation: generation, sequence: p1.records[1].seq))

        // Re-reading from oldest returns the exact same records (no server-side consumption)
        guard case .page(let replay) = try reopened.read(after: .oldest, limit: 2) else {
            Issue.record("Expected replayed page")
            return
        }
        #expect(replay == p1)

        // Second page continues from next cursor
        guard case .page(let p2) = try reopened.read(after: .cursor(p1.next), limit: 2) else {
            Issue.record("Expected second page")
            return
        }
        #expect(p2.records.map(\.record) == [c])
        #expect(!p2.hasMore)

        // Reading at tail returns empty page with same cursor
        guard case .page(let empty) = try reopened.read(after: .cursor(p2.next), limit: 10) else {
            Issue.record("Expected empty tail page")
            return
        }
        #expect(empty.records.isEmpty && !empty.hasMore && empty.next == p2.next)

        // `now` returns tail cursor with empty records
        guard case .page(let now) = try reopened.read(after: .now) else {
            Issue.record("Expected now page")
            return
        }
        #expect(now.generation == generation)
        #expect(now.records.isEmpty && now.next == p2.next)
    }

    @Test func retentionEvictsOldestRecordsAndFlagsExpiredCursors() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        // Retention of 4 KiB with 1 KiB maxRecordBytes for fast eviction testing
        let journal = try TraceJournal(file: path, retentionBytes: 4096, maxRecordBytes: 2048)
        guard case .page(let start) = try journal.read(after: .now) else {
            Issue.record("Expected start cursor")
            return
        }
        var ids: [UUID] = []
        for index in 0..<10 {
            let record = TraceRecord(
                id: UUID(), time: Date(timeIntervalSince1970: Double(1_700_000_000 + index)),
                connection: nil, kind: .received, link: .ble,
                bytes: Data(repeating: UInt8(index), count: 700))
            ids.append(record.id)
            try journal.append([record])
        }

        let stats = try journal.statistics()
        #expect(stats.bytes <= 4096)
        #expect(stats.evictedThrough > 0)
        #expect(stats.count < 10)

        // Old cursor before eviction must report expired with a valid resume cursor
        guard case .expired(let resume) = try journal.read(after: .cursor(start.next)) else {
            Issue.record("Expected cursor_expired")
            return
        }
        #expect(resume.sequence == stats.evictedThrough)

        // Resuming from the reported resume cursor succeeds and returns only retained newest records
        guard case .page(let resumed) = try journal.read(after: .cursor(resume), limit: 20) else {
            Issue.record("Expected resumed page")
            return
        }
        #expect(resumed.records.count == stats.count)
        #expect(resumed.records.last?.record.id == ids.last)
    }

    @Test func statisticsMatchReopenedStoreAfterPruningAndRollback() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try TraceJournal(file: path, retentionBytes: 2048, maxRecordBytes: 1024)
        for index in 0..<6 {
            let records = [
                TraceRecord(id: UUID(), time: .now, connection: nil, kind: .omitted, text: "Excluded"),
                TraceRecord(id: UUID(), time: .now, connection: nil, kind: .diagnostic,
                    text: String(repeating: "x", count: 450 + index * 100)),
            ]
            try journal.append(records, dropped: index)
            let stats = try journal.statistics()
            #expect(try stats == TraceJournal(file: path).statistics())
            #expect(stats.bytes <= 2048)
            #expect(stats.dropped == index * (index + 1) / 2)
        }
        try journal.append([], dropped: 2)
        let before = try journal.statistics()
        #expect(before.dropped == 17)
        #expect(before.evictedThrough > 0)
        let duplicate = TraceRecord(id: UUID(), time: .now, connection: nil, kind: .diagnostic)
        #expect(throws: TraceJournal.Failure.self) { try journal.append([duplicate, duplicate], dropped: 3) }
        #expect(try journal.statistics() == before)
        try journal.append([duplicate])
        #expect(try journal.statistics() == TraceJournal(file: path).statistics())
    }

    @Test func resetRotatesGenerationAndRejectsOldCursors() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try TraceJournal(file: path)
        let first = TraceRecord(id: UUID(), time: Date(timeIntervalSince1970: 1_700_000_010), connection: nil, kind: .diagnostic, text: "Before reset")
        try journal.append([first])
        guard case .page(let before) = try journal.read(after: .oldest) else {
            Issue.record("Expected initial page")
            return
        }
        let nextGeneration = try journal.reset()
        #expect(nextGeneration != before.generation)
        #expect(try journal.statistics() == LogStatistics())

        guard case .reset(let resume) = try journal.read(after: .cursor(before.next)) else {
            Issue.record("Expected cursor_reset")
            return
        }
        #expect(resume == LogCursor(generation: nextGeneration, sequence: 0))
    }

    @Test func oversizedSingleRecordBecomesOmittedPlaceholderInsteadOfStallingPages() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try TraceJournal(file: path, retentionBytes: 64 * 1024, maxRecordBytes: 1024)
        let huge = TraceRecord(
            id: UUID(), time: Date(timeIntervalSince1970: 1_700_000_020), connection: nil, kind: .received,
            link: .mfi, bytes: Data(repeating: 0xab, count: 4096))
        try journal.append([huge])
        guard case .page(let page) = try journal.read(after: .oldest, limit: 10, maxBytes: 1024) else {
            Issue.record("Expected page")
            return
        }
        #expect(page.records.count == 1)
        #expect(page.records[0].record.kind == .omitted)
        #expect(page.records[0].record.bytes == nil)
    }

    @Test func appendIsAtomicAndCorruptStoreThrowsUntilDestroyed() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = TraceRecord(id: UUID(), time: Date(timeIntervalSince1970: 1_700_000_030), connection: nil, kind: .diagnostic, text: "Test")
        let journal = try TraceJournal(file: path)
        #expect(throws: (any Error).self) { try journal.append([sample, sample]) }
        #expect(try journal.statistics().count == 0)

        let bad = root.appending(path: "corrupt.sqlite")
        try Data(repeating: 0xdd, count: 2048).write(to: bad)
        #expect(throws: (any Error).self) { try TraceJournal(file: bad) }
        try TraceJournal.destroy(file: bad)
        let recovered = try TraceJournal(file: bad)
        #expect(try recovered.statistics().count == 0)
    }
}

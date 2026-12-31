import Foundation
import SQLite3

public struct LogStatistics: Equatable, Sendable {
    public internal(set) var count = 0
    public internal(set) var omitted = 0
    public internal(set) var bytes: Int64 = 0
    public internal(set) var evictedThrough: Int64 = 0
    public internal(set) var dropped = 0
}

enum JournalRead: Equatable, Sendable {
    case page(LogsPage)
    case expired(resume: LogCursor)
    case reset(resume: LogCursor)
    case invalid(String)
}

/// Owned by the relay service actor, never by the Bluetooth or view event loop.
final class TraceJournal {
    private let db: OpaquePointer
    private let retentionBytes: Int64
    private let maxRecordBytes: Int
    private var cached: LogStatistics?
    private let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    struct Failure: LocalizedError {
        let code: Int32
        var errorDescription: String? {
            if code == SQLITE_FULL { return "There isn’t enough space to save logs." }
            return "The communication log is unavailable (SQLite \(code))."
        }
    }

    init(
        file: URL,
        retentionBytes: Int64 = RelayProtocol.defaultRetentionBytes,
        maxRecordBytes: Int = RelayProtocol.maxPageBytes
    ) throws {
        self.retentionBytes = max(retentionBytes, Int64(maxRecordBytes))
        self.maxRecordBytes = maxRecordBytes
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        #if os(iOS)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: folder.path)
        #endif
        var opened: OpaquePointer?
        let code = sqlite3_open_v2(
            file.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil)
        guard code == SQLITE_OK, let opened else {
            if let opened { sqlite3_close(opened) }
            throw Failure(code: code)
        }
        db = opened
        try execute(
            """
            PRAGMA auto_vacuum=FULL;
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS meta(
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                generation TEXT NOT NULL,
                evicted_through INTEGER NOT NULL DEFAULT 0,
                dropped INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS trace(
                sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                id TEXT NOT NULL UNIQUE,
                record BLOB NOT NULL,
                omitted INTEGER NOT NULL
            );
            """)
        try ensureMeta()
    }

    deinit { sqlite3_close(db) }

    static func destroy(file: URL) throws {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let target = URL(fileURLWithPath: file.path + suffix)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        }
    }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw Failure(code: code) }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func statement<T>(_ sql: String, body: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &prepared, nil))
        guard let prepared else { throw Failure(code: SQLITE_ERROR) }
        defer { sqlite3_finalize(prepared) }
        return try body(prepared)
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            if sqlite3_get_autocommit(db) == 0 { try? execute("ROLLBACK") }
            cached = nil
            throw error
        }
    }

    private func finishRow(_ stmt: OpaquePointer) throws {
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw Failure(code: code) }
        try check(sqlite3_reset(stmt))
    }

    private func ensureMeta() throws {
        try transaction {
            try statement("INSERT OR IGNORE INTO meta(singleton,generation,evicted_through,dropped) VALUES(1,?,0,0)") {
                stmt in
                try check(sqlite3_bind_text(stmt, 1, UUID().uuidString, -1, copy))
                try finishRow(stmt)
            }
        }
    }

    private func readMeta() throws -> (generation: UUID, evictedThrough: Int64, dropped: Int) {
        try statement("SELECT generation, evicted_through, dropped FROM meta WHERE singleton=1") { stmt in
            let code = sqlite3_step(stmt)
            guard code == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0),
                let generation = UUID(uuidString: String(cString: ptr))
            else { throw Failure(code: code == SQLITE_ROW ? SQLITE_CORRUPT : code) }
            return (generation, sqlite3_column_int64(stmt, 1), Int(sqlite3_column_int64(stmt, 2)))
        }
    }

    func generation() throws -> UUID { try readMeta().generation }

    func append(_ records: [TraceRecord]) throws {
        guard !records.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        var preparedRows: [(id: String, bytes: Data, omitted: Bool)] = []
        preparedRows.reserveCapacity(records.count)
        for record in records {
            var data = try encoder.encode(record)
            var omitted = record.kind == .omitted
            if data.count > maxRecordBytes {
                let placeholder = TraceRecord(
                    id: record.id, time: record.time, connection: record.connection, kind: .omitted,
                    link: record.link, text: "Record exceeded transfer size limit",
                    chunk: record.chunk, frame: record.frame, offset: record.offset,
                    size: record.size ?? record.bytes?.count, bus: record.bus,
                    sequence: record.sequence, acknowledgment: record.acknowledgment)
                data = try encoder.encode(placeholder)
                omitted = true
            }
            preparedRows.append((record.id.uuidString, data, omitted))
        }

        try transaction {
            try statement("INSERT INTO trace(id,record,omitted) VALUES(?,?,?)") { stmt in
                for row in preparedRows {
                    try check(sqlite3_bind_text(stmt, 1, row.id, -1, copy))
                    try row.bytes.withUnsafeBytes { raw in
                        try check(sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), copy))
                    }
                    try check(sqlite3_bind_int(stmt, 3, row.omitted ? 1 : 0))
                    try finishRow(stmt)
                }
            }
            try trimToRetention()
        }
        cached = nil
    }

    private func trimToRetention() throws {
        var total = try statement("SELECT COALESCE(sum(length(record)), 0) FROM trace") { stmt -> Int64 in
            let code = sqlite3_step(stmt)
            guard code == SQLITE_ROW else { throw Failure(code: code) }
            return sqlite3_column_int64(stmt, 0)
        }
        guard total > retentionBytes else { return }

        var maxEvicted: Int64 = 0
        var toDelete: [Int64] = []
        try statement("SELECT sequence, length(record) FROM trace ORDER BY sequence ASC") { stmt in
            while total > retentionBytes {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw Failure(code: code) }
                let seq = sqlite3_column_int64(stmt, 0)
                let size = sqlite3_column_int64(stmt, 1)
                // Always retain at least the newest row if it is the last remaining row.
                if total - size == 0 { break }
                toDelete.append(seq)
                maxEvicted = seq
                total -= size
            }
        }
        guard let last = toDelete.last else { return }
        try statement("DELETE FROM trace WHERE sequence <= ?") { stmt in
            try check(sqlite3_bind_int64(stmt, 1, last))
            try finishRow(stmt)
        }
        try statement("UPDATE meta SET evicted_through = max(evicted_through, ?) WHERE singleton = 1") { stmt in
            try check(sqlite3_bind_int64(stmt, 1, maxEvicted))
            try finishRow(stmt)
        }
    }

    func recordDropped(_ count: Int) throws {
        guard count > 0 else { return }
        try transaction {
            try statement("UPDATE meta SET dropped = dropped + ? WHERE singleton = 1") { stmt in
                try check(sqlite3_bind_int64(stmt, 1, Int64(count)))
                try finishRow(stmt)
            }
        }
        cached = nil
    }

    func read(
        after: LogsAfter,
        limit: Int = RelayProtocol.defaultLogLimit,
        maxBytes: Int = RelayProtocol.maxPageBytes
    ) throws -> JournalRead {
        let clampedLimit = max(1, min(limit, RelayProtocol.maxLogLimit))
        try execute("BEGIN DEFERRED")
        do {
            let meta = try readMeta()
            let maxSeq = try statement("SELECT COALESCE(max(sequence), 0) FROM trace") { stmt -> Int64 in
                let code = sqlite3_step(stmt)
                guard code == SQLITE_ROW else { throw Failure(code: code) }
                return sqlite3_column_int64(stmt, 0)
            }
            let ceiling = max(maxSeq, meta.evictedThrough)
            let result: JournalRead
            switch after {
            case .now:
                result = .page(
                    LogsPage(
                        generation: meta.generation, records: [],
                        next: LogCursor(generation: meta.generation, sequence: ceiling),
                        hasMore: false, dropped: meta.dropped))
            case .oldest:
                result = try fetchPage(
                    afterSequence: meta.evictedThrough, meta: meta, limit: clampedLimit, maxBytes: maxBytes)
            case .cursor(let cursor):
                if cursor.generation != meta.generation {
                    result = .reset(resume: LogCursor(generation: meta.generation, sequence: meta.evictedThrough))
                } else if cursor.sequence < meta.evictedThrough {
                    result = .expired(resume: LogCursor(generation: meta.generation, sequence: meta.evictedThrough))
                } else if cursor.sequence > ceiling {
                    result = .invalid("Cursor sequence \(cursor.sequence) is ahead of stored logs (\(ceiling)).")
                } else {
                    result = try fetchPage(
                        afterSequence: cursor.sequence, meta: meta, limit: clampedLimit, maxBytes: maxBytes)
                }
            }
            try execute("COMMIT")
            return result
        } catch {
            if sqlite3_get_autocommit(db) == 0 { try? execute("ROLLBACK") }
            throw error
        }
    }

    private func fetchPage(
        afterSequence: Int64,
        meta: (generation: UUID, evictedThrough: Int64, dropped: Int),
        limit: Int,
        maxBytes: Int
    ) throws -> JournalRead {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        var entries: [LogEntry] = []
        var usedBytes = 0
        var hasMore = false
        try statement("SELECT sequence, record FROM trace WHERE sequence > ? ORDER BY sequence ASC LIMIT ?") { stmt in
            try check(sqlite3_bind_int64(stmt, 1, afterSequence))
            try check(sqlite3_bind_int(stmt, 2, Int32(limit + 1)))
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 1) else {
                    throw Failure(code: code)
                }
                let seq = sqlite3_column_int64(stmt, 0)
                let size = Int(sqlite3_column_bytes(stmt, 1))
                if entries.count >= limit || (!entries.isEmpty && usedBytes + size > maxBytes) {
                    hasMore = true
                    break
                }
                let data = Data(bytes: ptr, count: size)
                let record = try decoder.decode(TraceRecord.self, from: data)
                entries.append(LogEntry(seq: seq, record: record))
                usedBytes += size
            }
        }
        let nextSeq = entries.last?.seq ?? afterSequence
        return .page(
            LogsPage(
                generation: meta.generation, records: entries,
                next: LogCursor(generation: meta.generation, sequence: nextSeq),
                hasMore: hasMore, dropped: meta.dropped))
    }

    func statistics() throws -> LogStatistics {
        if let cached { return cached }
        let meta = try readMeta()
        let result = try statement(
            "SELECT count(*), COALESCE(sum(omitted), 0), COALESCE(sum(length(record)), 0) FROM trace"
        ) { stmt in
            let code = sqlite3_step(stmt)
            guard code == SQLITE_ROW else { throw Failure(code: code) }
            return LogStatistics(
                count: Int(sqlite3_column_int64(stmt, 0)),
                omitted: Int(sqlite3_column_int64(stmt, 1)),
                bytes: sqlite3_column_int64(stmt, 2),
                evictedThrough: meta.evictedThrough,
                dropped: meta.dropped)
        }
        cached = result
        return result
    }

    @discardableResult
    func reset() throws -> UUID {
        let next = UUID()
        try transaction {
            try execute("DELETE FROM trace")
            try statement("UPDATE meta SET generation = ?, evicted_through = 0, dropped = 0 WHERE singleton = 1") {
                stmt in
                try check(sqlite3_bind_text(stmt, 1, next.uuidString, -1, copy))
                try finishRow(stmt)
            }
        }
        cached = nil
        try check(sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil))
        return next
    }
}

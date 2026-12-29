import Foundation
import SQLite3

public struct LogStatistics: Equatable, Sendable {
    public internal(set) var pending = 0
    public internal(set) var sent = 0
    public internal(set) var omitted = 0
    public internal(set) var bytes: Int64 = 0
    public internal(set) var sentBytes: Int64 = 0
    public var pendingBytes: Int64 { bytes - sentBytes }
}

/// Owned by the recorder actor, never by the Bluetooth or view event loop.
final class TraceJournal {
    private let db: OpaquePointer
    // The iPhone recorder is the only writer. Avoid rescanning audio history on every receipt.
    private var totals: LogStatistics?
    private let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    struct Failure: LocalizedError {
        let code: Int32
        var errorDescription: String? {
            if code == SQLITE_FULL { return "There isn’t enough space to save logs." }
            return "The communication log is unavailable (SQLite \(code))."
        }
    }

    init(file: URL) throws {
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
            CREATE TABLE IF NOT EXISTS trace(
                sequence INTEGER PRIMARY KEY,
                id TEXT NOT NULL UNIQUE,
                record BLOB NOT NULL,
                omitted INTEGER NOT NULL,
                sent INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS trace_pending ON trace(sent,sequence);
            """)
    }

    deinit { sqlite3_close(db) }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw Failure(code: code) }
    }

    fileprivate func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    fileprivate func statement<T>(_ sql: String, body: (OpaquePointer) throws -> T) throws -> T {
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
            if sqlite3_get_autocommit(db) == 0 { try execute("ROLLBACK") }
            throw error
        }
    }

    private func finishRow(_ stmt: OpaquePointer) throws {
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw Failure(code: code) }
        try check(sqlite3_reset(stmt))
    }

    func append(_ records: [TraceRecord]) throws {
        guard !records.isEmpty else { return }
        var length: Int64 = 0
        var omitted = 0
        try transaction {
            try statement("INSERT INTO trace(id,record,omitted) VALUES(?,?,?)") { stmt in
                let encoder = JSONEncoder()
                for record in records {
                    let bytes = try encoder.encode(record)
                    length += Int64(bytes.count)
                    if record.kind == .omitted { omitted += 1 }
                    try check(sqlite3_bind_text(stmt, 1, record.id.uuidString, -1, copy))
                    try bytes.withUnsafeBytes { raw in
                        try check(sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), copy))
                    }
                    try check(sqlite3_bind_int(stmt, 3, record.kind == .omitted ? 1 : 0))
                    try finishRow(stmt)
                }
            }
        }
        totals?.pending += records.count
        totals?.omitted += omitted
        totals?.bytes += length
    }

    func pending(limit: Int) throws -> [TraceRecord] {
        var records: [TraceRecord] = []
        try enumerate(limit: limit) { records.append($0) }
        return records
    }

    fileprivate func enumerate(limit: Int, _ visit: (TraceRecord) throws -> Void) throws {
        try statement("SELECT record FROM trace WHERE sent=0 ORDER BY sequence LIMIT ?") { stmt in
            try check(sqlite3_bind_int(stmt, 1, Int32(limit)))
            let decoder = JSONDecoder()
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { return }
                guard code == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) else { throw Failure(code: code) }
                let data = Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
                try visit(decoder.decode(TraceRecord.self, from: data))
            }
        }
    }

    fileprivate func contains(_ record: TraceRecord) throws -> Bool {
        try statement("SELECT record FROM trace WHERE id=?") { stmt in
            try check(sqlite3_bind_text(stmt, 1, record.id.uuidString, -1, copy))
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return false }
            guard code == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) else { throw Failure(code: code) }
            let data = Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
            guard try JSONDecoder().decode(TraceRecord.self, from: data) == record else {
                throw RelayError.invalidPacket
            }
            return true
        }
    }

    func acknowledge(_ ids: [UUID]) throws {
        var accepted = 0
        var acceptedBytes: Int64 = 0
        try transaction {
            try statement("UPDATE trace SET sent=1 WHERE id=? AND sent=0 RETURNING length(record)") { stmt in
                for id in ids {
                    try check(sqlite3_bind_text(stmt, 1, id.uuidString, -1, copy))
                    switch sqlite3_step(stmt) {
                    case SQLITE_ROW:
                        accepted += 1
                        acceptedBytes += sqlite3_column_int64(stmt, 0)
                        try finishRow(stmt)
                    case SQLITE_DONE:
                        try check(sqlite3_reset(stmt))
                    case let error:
                        throw Failure(code: error)
                    }
                }
            }
        }
        totals?.pending -= accepted
        totals?.sent += accepted
        totals?.sentBytes += acceptedBytes
    }

    func statistics() throws -> LogStatistics {
        if let totals { return totals }
        let result = try statement(
            """
            SELECT count(*), sum(sent), sum(omitted), sum(length(record)),
                   sum(length(record)) FILTER (WHERE sent=1)
            FROM trace
            """
        ) {
            stmt in
            let code = sqlite3_step(stmt)
            guard code == SQLITE_ROW else { throw Failure(code: code) }
            let sent = Int(sqlite3_column_int64(stmt, 1))
            return LogStatistics(
                pending: Int(sqlite3_column_int64(stmt, 0)) - sent, sent: sent,
                omitted: Int(sqlite3_column_int64(stmt, 2)), bytes: sqlite3_column_int64(stmt, 3),
                sentBytes: sqlite3_column_int64(stmt, 4))
        }
        totals = result
        return result
    }

    func clearSent() throws {
        try execute("DELETE FROM trace WHERE sent=1")
        totals = nil
        try check(sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil))
    }
}

#if os(macOS)
/// Acknowledge only after a durable commit. Duplicate UUIDs must carry identical content.
package final class MacArchive {
    private let journal: TraceJournal

    package init(file: URL) throws {
        journal = try TraceJournal(file: file)
        try journal.execute("PRAGMA synchronous=FULL")
    }

    package func receive(_ item: TraceRecord) throws {
        if try !journal.contains(item) { try journal.append([item]) }
    }

    package func enumerate(_ body: (TraceRecord) throws -> Void) throws {
        try journal.enumerate(limit: -1, body)
    }
}
#endif

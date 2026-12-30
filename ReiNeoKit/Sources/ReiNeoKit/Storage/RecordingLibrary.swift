import Foundation

public struct SavedRecording: Sendable, Identifiable, Equatable, Codable {
    public enum Kind: String, Codable, Sendable { case recording, lifeLog }
    public let id: UUID
    public let kind: Kind
    public let started: Date
    public internal(set) var duration: TimeInterval = 0
    public internal(set) var markers: [TimeInterval] = []
    public internal(set) var complete = false
}

enum RecordingError: LocalizedError {
    case lowStorage, unavailable, backlog, inUse, inconsistent

    var errorDescription: String? {
        switch self {
        case .lowStorage: "Free up space on your iPhone before recording."
        case .unavailable: "Couldn’t save the recording on this iPhone."
        case .backlog: "Recording stopped because storage couldn’t keep up."
        case .inUse: "The recording is still being saved."
        case .inconsistent: "A saved recording is damaged."
        }
    }
}

/// Bounded, in-order disk writes. Closing the stream drains accepted audio even after disconnection.
final class RecordingSink: Sendable {
    enum Event: Sendable {
        case batch(OpusBatch)
        case marker
    }
    typealias Events = AsyncThrowingStream<Event, Error>
    struct Interrupted: Error {}

    private let input: Events.Continuation
    let result: Task<SavedRecording?, Error>

    init(input: Events.Continuation, result: Task<SavedRecording?, Error>) {
        self.input = input
        self.result = result
    }

    deinit { finish(complete: false) }

    func append(_ batch: OpusBatch) throws { try enqueue(.batch(batch)) }
    func mark() throws { try enqueue(.marker) }

    private func enqueue(_ event: Event) throws {
        guard case .enqueued = input.yield(event) else { throw RecordingError.backlog }
    }

    func finish(complete: Bool) {
        // Termination cannot be dropped, even when the last packet filled the buffer.
        input.finish(throwing: complete ? nil : Interrupted())
    }
}

public actor RecordingLibrary {
    private let directory: URL
    private var active: Set<UUID> = []

    init(directory: URL = LocalStorage.Category.recordings.directory) {
        self.directory = directory
    }

    private func folder(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    public func audioURL(_ id: UUID) -> URL { folder(id).appending(path: "Recording.caf") }
    private func spool(_ id: UUID) -> URL { folder(id).appending(path: "capture.part") }
    private func index(_ id: UUID) -> URL { folder(id).appending(path: "recording.json") }

    private func write(_ entry: SavedRecording) throws {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONEncoder().encode(entry).write(to: index(entry.id), options: options)
    }

    private func checkSpace(required: Int64) throws {
        let info = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let bytes = info[.systemFreeSize] as? NSNumber else { throw RecordingError.unavailable }
        guard bytes.int64Value >= required + 32 * 1024 * 1024 else { throw RecordingError.lowStorage }
    }

    func begin(kind: SavedRecording.Kind) throws -> RecordingSink {
        let entry = SavedRecording(id: UUID(), kind: kind, started: .now)
        let manager = FileManager.default
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        try checkSpace(required: 0)
        try manager.createDirectory(
            at: folder(entry.id), withIntermediateDirectories: false, attributes: attributes)
        do {
            try write(entry)
            try Data().write(to: spool(entry.id), options: .withoutOverwriting)
        } catch {
            try manager.removeItem(at: folder(entry.id))
            throw error
        }
        active.insert(entry.id)
        let stream = RecordingSink.Events.makeStream(bufferingPolicy: .bufferingOldest(128))
        let result = Task {
            defer {
                stream.continuation.finish()
                active.remove(entry.id)
            }
            try await capture(entry, events: stream.stream)
            return try finalize(entry.id)
        }
        return RecordingSink(input: stream.continuation, result: result)
    }

    private func capture(_ initial: SavedRecording, events: RecordingSink.Events) async throws {
        var entry = initial
        let file = try FileHandle(forWritingTo: spool(entry.id))
        var samples = 0
        var written: Int64 = 0
        var checkAt: Int64 = 1_048_576
        do {
            for try await event in events {
                switch event {
                case .batch(let batch):
                    try file.write(contentsOf: batch.bytes)
                    samples += batch.samples
                    written += Int64(batch.bytes.count)
                    if written >= checkAt {
                        try checkSpace(required: written + written / 16)
                        checkAt = written + 1_048_576
                    }
                case .marker:
                    entry.markers.append(Double(samples) / Double(OpusBatch.rate))
                    try write(entry)
                }
            }
            try Task.checkCancellation()
            try file.synchronize()
            entry.complete = true
            try write(entry)
        } catch is RecordingSink.Interrupted {
            // The spool contains all accepted packets. Keep the original incomplete status.
        }
        try file.close()
    }

    private func finalize(_ id: UUID) throws -> SavedRecording? {
        let manager = FileManager.default
        let temporary = spool(id)
        var item = try JSONDecoder().decode(SavedRecording.self, from: Data(contentsOf: index(id)))
        guard item.id == id else { throw RecordingError.inconsistent }
        let destination = audioURL(id)
        if manager.fileExists(atPath: temporary.path) {
            let frames = try OpusArchive.save(from: temporary, to: destination)
            guard frames > 0 else {
                try manager.removeItem(at: folder(id))
                return nil
            }
            item.duration = Double(frames) / Double(OpusBatch.rate)
            item.markers.removeAll { $0 > item.duration }
            try write(item)
            try manager.removeItem(at: temporary)
        }
        guard item.duration > 0, manager.fileExists(atPath: destination.path) else {
            throw RecordingError.inconsistent
        }
        return item
    }

    /// Complete drafts left by a suspended or terminated process the next time the library is opened.
    public func list() throws -> [SavedRecording] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        let folders = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try folders.compactMap { folder -> SavedRecording? in
            guard let id = UUID(uuidString: folder.lastPathComponent), !active.contains(id) else { return nil }
            return try finalize(id)
        }.sorted { $0.started > $1.started }
    }

    public func delete(_ id: UUID) throws {
        guard !active.contains(id) else { throw RecordingError.inUse }
        try FileManager.default.removeItem(at: folder(id))
    }
}

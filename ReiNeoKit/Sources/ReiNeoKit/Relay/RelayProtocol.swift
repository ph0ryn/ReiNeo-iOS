import Foundation

package enum RelayProtocol {
    package static let version = 2
    package static let defaultPort: UInt16 = 33967
    package static let pskIdentity = "dev.ph0ryn.ReiNeo.mac/2"
    package static let maxSendBytes = 131_072
    package static let maxFrameBytes = 256 * 1024
    package static let maxPageBytes = 192 * 1024
    package static let defaultLogLimit = 100
    package static let maxLogLimit = 500
    package static let defaultRetentionBytes: Int64 = 64 * 1024 * 1024
}

package enum RelayError: LocalizedError, Equatable {
    case invalidAddress, invalidKey, invalidPort, invalidPacket, disconnected, incompatible, timeout, notConfigured

    package var errorDescription: String? {
        switch self {
        case .invalidAddress: "Enter a valid Tailscale IPv4 address (100.64.0.0/10)."
        case .invalidKey: "The Mac Link pairing key must contain 32 random bytes."
        case .invalidPort: "Choose a port from 1024 to 65535."
        case .invalidPacket: "Invalid Mac Link packet."
        case .disconnected: "Mac Link connection closed."
        case .incompatible: "The Mac Link protocol versions don’t match."
        case .timeout: "The iPhone didn’t respond in time."
        case .notConfigured: "Mac Link isn’t paired yet."
        }
    }
}

package enum TailscaleAddress {
    package static func isValid(_ address: String) -> Bool {
        let octets = address.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard octets.count == 4, octets.map(String.init).joined(separator: ".") == address else { return false }
        guard octets[0] == 100, (64...127).contains(octets[1]), address != "100.100.100.100" else { return false }
        return true
    }
}

package struct RelayPairing: Sendable, Codable, Equatable {
    package let version: Int
    package let address: String
    package let port: UInt16
    package let key: Data

    package init(version: Int = RelayProtocol.version, address: String, port: UInt16 = RelayProtocol.defaultPort, key: Data)
        throws
    {
        guard version == RelayProtocol.version else { throw RelayError.incompatible }
        guard TailscaleAddress.isValid(address) else { throw RelayError.invalidAddress }
        guard port >= 1024 else { throw RelayError.invalidPort }
        guard key.count == 32 else { throw RelayError.invalidKey }
        self.version = version
        self.address = address
        self.port = port
        self.key = key
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            version: fields.decode(Int.self, forKey: .version),
            address: fields.decode(String.self, forKey: .address),
            port: fields.decode(UInt16.self, forKey: .port),
            key: fields.decode(Data.self, forKey: .key))
    }
}

package struct LogCursor: Sendable, Codable, Equatable {
    package let generation: UUID
    package let sequence: Int64

    package init(generation: UUID, sequence: Int64) {
        self.generation = generation
        self.sequence = sequence
    }

    package var formatted: String { "\(generation.uuidString):\(sequence)" }

    package init?(parsing text: String) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
            let generation = UUID(uuidString: String(parts[0])),
            let sequence = Int64(parts[1]),
            sequence >= 0
        else { return nil }
        self.generation = generation
        self.sequence = sequence
    }
}

package enum LogsAfter: Sendable, Equatable {
    case oldest
    case now
    case cursor(LogCursor)
}

extension LogsAfter: Codable {
    package init(from decoder: any Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let keyword = try? single.decode(String.self) {
            switch keyword {
            case "oldest": self = .oldest
            case "now": self = .now
            default:
                throw DecodingError.dataCorruptedError(in: single, debugDescription: "Unknown cursor keyword.")
            }
            return
        }
        self = .cursor(try single.decode(LogCursor.self))
    }

    package func encode(to encoder: any Encoder) throws {
        var single = encoder.singleValueContainer()
        switch self {
        case .oldest: try single.encode("oldest")
        case .now: try single.encode("now")
        case .cursor(let cursor): try single.encode(cursor)
        }
    }
}

package struct TraceRecord: Sendable, Codable, Equatable {
    package enum Kind: String, Sendable, Codable {
        case received, written, diagnostic, omitted, deviceLog
    }
    package let id: UUID
    package let time: Date
    package let connection: UUID?
    package let kind: Kind
    package var link: Link?
    package var bytes: Data?
    package var text: String?
    package var chunk: UUID?
    package var frame: UUID?
    package var offset: Int?
    package var size: Int?
    package var bus: UInt8?
    package var sequence: UInt16?
    package var acknowledgment: Bool?

    package init(
        id: UUID, time: Date, connection: UUID?, kind: Kind, link: Link? = nil, bytes: Data? = nil,
        text: String? = nil, chunk: UUID? = nil, frame: UUID? = nil, offset: Int? = nil, size: Int? = nil,
        bus: UInt8? = nil, sequence: UInt16? = nil, acknowledgment: Bool? = nil
    ) {
        self.id = id
        self.time = time
        self.connection = connection
        self.kind = kind
        self.link = link
        self.bytes = bytes
        self.text = text
        self.chunk = chunk
        self.frame = frame
        self.offset = offset
        self.size = size
        self.bus = bus
        self.sequence = sequence
        self.acknowledgment = acknowledgment
    }
}

package struct LogEntry: Sendable, Codable, Equatable {
    package let seq: Int64
    package let record: TraceRecord

    package init(seq: Int64, record: TraceRecord) {
        self.seq = seq
        self.record = record
    }
}

package struct LogsPage: Sendable, Codable, Equatable {
    package let generation: UUID
    package let records: [LogEntry]
    package let next: LogCursor
    package let hasMore: Bool
    package let dropped: Int

    package init(generation: UUID, records: [LogEntry], next: LogCursor, hasMore: Bool, dropped: Int) {
        self.generation = generation
        self.records = records
        self.next = next
        self.hasMore = hasMore
        self.dropped = dropped
    }
}

package enum RelayErrorCode: String, Sendable, Codable, Equatable {
    case disabled
    case noGlasses = "no_glasses"
    case linkUnavailable = "link_unavailable"
    case busy
    case stale
    case invalid
    case cursorExpired = "cursor_expired"
    case cursorReset = "cursor_reset"
    case storageError = "storage_error"
    case incompatible
}

package struct RelayRequest: Sendable, Equatable {
    package enum Operation: Sendable, Equatable {
        case send(link: Link, bytes: Data)
        case logs(after: LogsAfter, limit: Int?)
    }

    package let version: Int
    package let id: UUID
    package let op: Operation

    package init(version: Int = RelayProtocol.version, id: UUID = UUID(), op: Operation) {
        self.version = version
        self.id = id
        self.op = op
    }
}

extension RelayRequest: Codable {
    private enum CodingKeys: String, CodingKey {
        case version, id, op, link, bytes, after, limit
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        id = try fields.decode(UUID.self, forKey: .id)
        let kind = try fields.decode(String.self, forKey: .op)
        switch kind {
        case "send":
            let link = try fields.decode(Link.self, forKey: .link)
            let bytes = try fields.decode(Data.self, forKey: .bytes)
            op = .send(link: link, bytes: bytes)
        case "logs":
            let after = try fields.decodeIfPresent(LogsAfter.self, forKey: .after) ?? .oldest
            let limit = try fields.decodeIfPresent(Int.self, forKey: .limit)
            op = .logs(after: after, limit: limit)
        default:
            throw DecodingError.dataCorruptedError(forKey: .op, in: fields, debugDescription: "Unknown operation.")
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(version, forKey: .version)
        try fields.encode(id, forKey: .id)
        switch op {
        case .send(let link, let bytes):
            try fields.encode("send", forKey: .op)
            try fields.encode(link, forKey: .link)
            try fields.encode(bytes, forKey: .bytes)
        case .logs(let after, let limit):
            try fields.encode("logs", forKey: .op)
            try fields.encode(after, forKey: .after)
            try fields.encodeIfPresent(limit, forKey: .limit)
        }
    }
}

package struct RelayResponse: Sendable, Equatable {
    package enum Result: Sendable, Equatable {
        case queued(connection: UUID, link: Link, bytes: Int)
        case logs(LogsPage)
        case error(code: RelayErrorCode, message: String, resume: LogCursor?)
    }

    package let id: UUID
    package let result: Result

    package init(id: UUID, result: Result) {
        self.id = id
        self.result = result
    }
}

extension RelayResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, ok, status, connection, link, bytes
        case generation, records, next, hasMore, dropped
        case code, message, resume
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        let ok = try fields.decode(Bool.self, forKey: .ok)
        if !ok {
            let code = try fields.decode(RelayErrorCode.self, forKey: .code)
            let message = try fields.decode(String.self, forKey: .message)
            let resume = try fields.decodeIfPresent(LogCursor.self, forKey: .resume)
            result = .error(code: code, message: message, resume: resume)
            return
        }
        if try fields.decodeIfPresent(String.self, forKey: .status) == "queued" {
            result = .queued(
                connection: try fields.decode(UUID.self, forKey: .connection),
                link: try fields.decode(Link.self, forKey: .link),
                bytes: try fields.decode(Int.self, forKey: .bytes))
            return
        }
        result = .logs(
            LogsPage(
                generation: try fields.decode(UUID.self, forKey: .generation),
                records: try fields.decode([LogEntry].self, forKey: .records),
                next: try fields.decode(LogCursor.self, forKey: .next),
                hasMore: try fields.decode(Bool.self, forKey: .hasMore),
                dropped: try fields.decode(Int.self, forKey: .dropped)))
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        switch result {
        case .queued(let connection, let link, let bytes):
            try fields.encode(true, forKey: .ok)
            try fields.encode("queued", forKey: .status)
            try fields.encode(connection, forKey: .connection)
            try fields.encode(link, forKey: .link)
            try fields.encode(bytes, forKey: .bytes)
        case .logs(let page):
            try fields.encode(true, forKey: .ok)
            try fields.encode(page.generation, forKey: .generation)
            try fields.encode(page.records, forKey: .records)
            try fields.encode(page.next, forKey: .next)
            try fields.encode(page.hasMore, forKey: .hasMore)
            try fields.encode(page.dropped, forKey: .dropped)
        case .error(let code, let message, let resume):
            try fields.encode(false, forKey: .ok)
            try fields.encode(code, forKey: .code)
            try fields.encode(message, forKey: .message)
            try fields.encodeIfPresent(resume, forKey: .resume)
        }
    }
}

import Foundation

package enum RelayError: LocalizedError, Equatable {
    case invalidAddress, invalidKey, invalidPort, invalidPacket, disconnected, incompatible, timeout

    package var errorDescription: String? {
        switch self {
        case .invalidAddress: "Enter your Mac’s Tailscale IPv4 address."
        case .invalidKey: "The Mac pairing key must contain 32 random bytes."
        case .invalidPort: "Choose a port from 1024 to 65535."
        case .invalidPacket: "Invalid Mac Link packet."
        case .disconnected: "Mac Link disconnected."
        case .incompatible: "The Mac Link versions don’t match."
        case .timeout: "The other device didn’t respond in time."
        }
    }
}

package struct RelayConfig: Sendable, Codable, Equatable {
    package let address: String
    package let port: UInt16
    package let key: Data

    package init(address: String, port: UInt16, key: Data) throws {
        let octets = address.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard octets.count == 4, octets.map(String.init).joined(separator: ".") == address,
            octets[0] == 100, (64...127).contains(octets[1]), address != "100.100.100.100"
        else {
            throw RelayError.invalidAddress
        }
        guard port >= 1024 else { throw RelayError.invalidPort }
        guard key.count == 32 else { throw RelayError.invalidKey }
        self.address = address
        self.port = port
        self.key = key
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            address: fields.decode(String.self, forKey: .address),
            port: fields.decode(UInt16.self, forKey: .port), key: fields.decode(Data.self, forKey: .key))
    }

    package static func generate(address: String, port: UInt16) throws -> Self {
        try Self(address: address, port: port, key: Handshake.random(count: 32))
    }
}

package struct RelayCommand: Sendable, Codable, Equatable {
    package let id: UUID
    package let connection: UUID
    package let link: Link
    package let bytes: Data
    package let issued: Date

    package init(connection: UUID, link: Link, bytes: Data, issued: Date = .now) {
        id = UUID()
        self.connection = connection
        self.link = link
        self.bytes = bytes
        self.issued = issued
    }

    package static func packet(bus: UInt8, payload: Data, number: UInt16) throws -> Data {
        try Frame(number: number, bus: bus, payload: payload, needsAck: true).encode()
    }

    package static func status() throws -> Data {
        try packet(
            bus: 15, payload: Message.command(1, "request_general_status").encoded,
            number: .random(in: 32768...65535))
    }
}

package enum CommandResult: String, Sendable, Codable {
    case accepted, disabled, stale, duplicate, expired, noLink, invalid
}

struct RelayControl {
    private var recent: [UUID: Date] = [:]

    mutating func accept(_ command: RelayCommand, active: UUID?, mfi: Bool, now: Date = .now) -> CommandResult {
        guard command.connection == active else { return .stale }
        guard command.link == .ble || mfi else { return .noLink }
        guard !command.bytes.isEmpty, command.bytes.count <= 131072 else { return .invalid }
        guard abs(command.issued.timeIntervalSince(now)) <= 10 else { return .expired }
        recent = recent.filter { now.timeIntervalSince($0.value) <= 10 }
        guard recent[command.id] == nil else { return .duplicate }
        recent[command.id] = command.issued
        return .accepted
    }
}

package struct RelayStatus: Sendable, Codable, Equatable {
    package let version: Int
    package let connection: UUID?
    package let mfi: Bool
    package let control: Bool
    package let logs: Bool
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
    package var media: Bool?
}

package enum RelayMessage: Sendable, Equatable, Codable {
    case hello(RelayStatus)
    case write(RelayCommand)
    case result(UUID, CommandResult)
    case reply(UUID, TraceRecord)
    case record(TraceRecord)
    case receipt(UUID)
    case ping(UInt64)
    case pong(UInt64)
}

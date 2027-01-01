import Foundation

extension GlassesInfo {
    public var supportsRewind: Bool { supports("small.recall.main", minimum: [1, 0, 0, 0]) }
}

struct RewindPacket: Sendable, Equatable {
    let id: String
    let number: Int
    let end: Bool
    let bytes: Data

    init(_ message: Message) throws {
        let body = try message.object()
        guard message.type == 1, let id = body["id"] as? String, !id.isEmpty, id.utf8.count <= 128,
            let flag = body["isFinish"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
            !message.data.isEmpty || flag.boolValue
        else { throw WireError.malformed }
        let number: Int?
        switch body["number"] {
        case let value as String: number = Int(value)
        case let value as NSNumber where CFGetTypeID(value) != CFBooleanGetTypeID(): number = value as? Int
        default: throw WireError.malformed
        }
        guard let number, UInt32(exactly: number) != nil else { throw WireError.malformed }
        self.id = id
        self.number = number
        end = flag.boolValue
        // frameCount is metadata. One glasses slice is one indexed input to the voice service.
        bytes = message.data
    }
}

struct RewindWindow {
    static let packetLimit = 1024
    static let byteLimit = 2_097_152
    private let maxCount: Int
    private let maxBytes: Int
    private var pending: [Int: RewindPacket] = [:]
    private var last: Int?
    private(set) var next = 0
    private(set) var pendingBytes = 0
    var finished: Bool { last.map { next > $0 } ?? false }

    init(maxCount: Int = Self.packetLimit, maxBytes: Int = Self.byteLimit) {
        self.maxCount = maxCount
        self.maxBytes = maxBytes
    }

    mutating func accept(_ packet: RewindPacket, hold: Bool = false) throws(RewindFailure) -> [RewindPacket] {
        let n = packet.number
        guard n >= next, !finished else { return [] }
        if let last {
            guard n <= last, packet.end == (n == last) else { return [] }
        }
        if packet.end, last == nil {
            last = n
            for key in pending.keys where key > n {
                if let item = pending.removeValue(forKey: key) { pendingBytes -= item.bytes.count }
            }
        }
        if n > next || hold {
            let bytes = pendingBytes - (pending[n]?.bytes.count ?? 0) + packet.bytes.count
            guard bytes <= maxBytes, pending.count < maxCount || pending[n] != nil else {
                throw RewindFailure.overflow
            }
            pending[n] = packet
            pendingBytes = bytes
            return []
        }
        next += 1
        return [packet] + drain()
    }

    mutating func drain() -> [RewindPacket] {
        var result: [RewindPacket] = []
        while let item = pending.removeValue(forKey: next) {
            next += 1
            pendingBytes -= item.bytes.count
            result.append(item)
        }
        return result
    }
}

enum RewindFailure: Error, Equatable {
    case overflow, unavailable, network, timeout
    case service(VoiceFailure)

    init(_ error: Error) {
        switch VoiceFailure(error) {
        case .timedOut: self = .timeout
        case .disconnected, .cloud(.serviceUnavailable): self = .network
        case let failure: self = .service(failure)
        }
    }

    func message(_ id: String) throws -> Message {
        let details: (String, String, String) =
            switch self {
            case .service: ("1000", "", "Service error")
            case .overflow: ("1000", "buffer_overflow", "Service error")
            case .unavailable: ("10001", "", "App initialization error")
            case .network: ("1003", "", "Network error")
            case .timeout: ("1006", "", "Service error")
            }
        return try Message(type: 3, object: ["id": id, "code": details.0, "message": details.1, "text": details.2])
    }
}

struct RewindText {
    let id: String
    private var next = 0
    private var lastRound = ""
    private(set) var lastText = ""

    init(id: String) { self.id = id }

    mutating func line(round: String, text: String, final: Bool) throws -> Message? {
        guard !round.isEmpty, round.utf8.count <= 128, text.utf8.count <= 8192 else { throw WireError.malformed }
        if text.isEmpty && (!final || lastText.isEmpty || lastRound != round) { return nil }
        if !text.isEmpty { lastText = text }
        lastRound = round
        let message = try packet(final: final, end: false)
        next += 1
        return message
    }

    private func packet(final: Bool, end: Bool) throws -> Message {
        try Message(
            type: 2,
            object: [
                "id": id, "number": next, "text": lastText, "translation": "",
                "roundId": lastRound, "status": final ? 1 : 0, "isFinish": end,
            ])
    }

    func finish() throws -> [Message] {
        let close = try Message(type: 3, object: ["id": id, "code": "200", "message": "", "text": "Session ended"])
        if lastText.isEmpty { return [close] }
        return try [packet(final: true, end: true), close]
    }
}

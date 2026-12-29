import Foundation

enum Payload: Equatable, Sendable {
    case capabilities(CapabilityPacket)
    case message(UInt8, Message)
    case pairing([TLV])
    case transfer(UInt8, Transfer)
    case developer(SLPRecord)
    case muse(Muse)
    case opaque(UInt8, Data)

    init(bus: UInt8, bytes: Data) throws {
        switch bus {
        case 6: self = .capabilities(try CapabilityPacket(bytes))
        case 25 where bytes.first(where: { ![9, 10, 13, 32].contains($0) }) == 0x7b:
            guard let text = String(data: bytes, encoding: .utf8) else { throw WireError.malformed }
            self = .message(25, Message(type: 1, text: text))
        case 9, 11, 13, 14, 15, 19...23, 25, 27, 29, 32:
            self = .message(bus, try Message(decoding: bytes))
        case 16: self = .pairing(try TLV.parse(bytes))
        case 17, 18: self = .transfer(bus, try Transfer(decoding: bytes))
        case 26: self = .developer(try SLPRecord(decoding: bytes))
        case 28: self = .muse(try Muse(bytes))
        default: self = .opaque(bus, bytes)
        }
    }

    var bus: UInt8 {
        switch self {
        case .capabilities: 6
        case .message(let bus, _), .transfer(let bus, _), .opaque(let bus, _): bus
        case .pairing: 16
        case .developer: 26
        case .muse: 28
        }
    }

    func encoded() throws -> Data {
        switch self {
        case .capabilities(let value): try value.encoded()
        case .message(_, let message): message.encoded
        case .pairing(let items): Data(items.flatMap(\.encoded))
        case .transfer(_, let packet): try packet.encoded()
        case .developer(let record): try record.encoded()
        case .muse(let message): try message.encoded()
        case .opaque(_, let data): data
        }
    }
}

enum CapabilityPacket: Equatable, Sendable {
    case query
    case response(String, [String: String])
    case update([String: String])

    private struct Body: Codable {
        var type: Int
        var ret: String?
        var capabilities: [[String: String]]?
    }

    init(_ data: Data) throws {
        guard data.count <= 8192 else { throw WireError.tooLarge }
        let body = try JSONDecoder().decode(Body.self, from: data)
        if body.type == 1 {
            self = .query
            return
        }
        var values: [String: String] = [:]
        for item in body.capabilities ?? [] {
            guard item.count == 1, let (key, value) = item.first, values[key] == nil else {
                throw WireError.malformed
            }
            values[key] = value
        }
        _ = try Self.checked(values)
        switch body.type {
        case 2:
            guard let result = body.ret else { throw WireError.malformed }
            self = .response(result, values)
        case 3:
            guard body.capabilities != nil else { throw WireError.malformed }
            self = .update(values)
        default: throw WireError.unsupported
        }
    }

    private static func checked(_ values: [String: String]) throws -> [[String: String]] {
        guard values.count <= 128 else { throw WireError.tooLarge }
        return try values.sorted { $0.key < $1.key }.map { key, value in
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            let name = key.split(separator: ".", omittingEmptySubsequences: false)
            guard key.utf8.count <= 32, name.count == 3, !name.contains(""),
                parts.count == 4, parts.allSatisfy({ UInt32($0) != nil })
            else { throw WireError.malformed }
            return [key: value]
        }
    }

    func encoded() throws -> Data {
        let value: Body =
            switch self {
            case .query: Body(type: 1)
            case .response(let result, let data): Body(type: 2, ret: result, capabilities: try Self.checked(data))
            case .update(let data): Body(type: 3, capabilities: try Self.checked(data))
            }
        let data = try JSONEncoder().encode(value)
        guard data.count <= 8192 else { throw WireError.tooLarge }
        return data
    }
}

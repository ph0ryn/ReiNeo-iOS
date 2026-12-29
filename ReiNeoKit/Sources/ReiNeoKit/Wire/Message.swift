import Foundation

/// The shared protobuf envelope. Its sequence is independent of the transport number.
struct Message: Equatable, Sendable {
    var version: UInt32 = 1
    var type: UInt32
    var text = ""
    var data = Data()
    var sequence: UInt32 = 0
    var mode: UInt32 = 0

    var encoded: Data {
        var bytes = Data()
        bytes.integer(1, version)
        bytes.integer(2, type)
        bytes.blob(3, Data(text.utf8))
        bytes.blob(4, data)
        bytes.integer(5, sequence)
        bytes.integer(6, mode)
        return bytes
    }
}

extension Message {
    init(decoding bytes: Data) throws {
        self.init(version: 0, type: 0)
        var buffer = bytes
        while !buffer.isEmpty {
            let key = try buffer.varint()
            guard key >= 8, key <= UInt32.max else { throw WireError.malformed }
            let field = key >> 3
            switch key & 7 {
            case 0:
                let raw = try buffer.varint()
                guard [1, 2, 5, 6].contains(field) else { continue }
                guard let value = UInt32(exactly: raw) else { throw WireError.malformed }
                switch field {
                case 1: version = value
                case 2: type = value
                case 5: sequence = value
                default: mode = value
                }
            case 1: _ = try buffer.take(8)
            case 2:
                guard let length = Int(exactly: try buffer.varint()) else { throw WireError.tooLarge }
                let value = try buffer.take(length)
                if field == 3 {
                    guard let string = String(data: value, encoding: .utf8) else { throw WireError.malformed }
                    text = string
                } else if field == 4 {
                    data = Data(value)
                }
            case 5: _ = try buffer.take(4)
            default: throw WireError.unsupported
            }
        }
    }
}

extension Data {
    mutating func varint() throws -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: 0, through: 63, by: 7) {
            guard let byte = popFirst() else { throw WireError.truncated }
            guard shift < 63 || byte <= 1 else { throw WireError.malformed }
            value |= UInt64(byte & 0x7f) << shift
            if byte < 128 { return value }
        }
        throw WireError.malformed
    }

    mutating func appendVarint(_ value: UInt64) {
        var remaining = value
        while remaining >= 128 {
            append(UInt8(truncatingIfNeeded: remaining) | 128)
            remaining >>= 7
        }
        append(UInt8(remaining))
    }

    mutating func integer(_ field: UInt64, _ value: some UnsignedInteger) {
        guard value > 0 else { return }
        appendVarint(field << 3)
        appendVarint(UInt64(value))
    }

    mutating func blob(_ field: UInt64, _ data: Data) {
        guard !data.isEmpty else { return }
        appendVarint(field << 3 | 2)
        appendVarint(UInt64(data.count))
        append(data)
    }
}

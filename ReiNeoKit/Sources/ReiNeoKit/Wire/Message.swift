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
        let fields = try Protobuf(bytes)
        try self.init(version: fields.unsigned(1), type: fields.unsigned(2), text: fields.text(3),
                      data: fields.bytes(4), sequence: fields.unsigned(5), mode: fields.unsigned(6))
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

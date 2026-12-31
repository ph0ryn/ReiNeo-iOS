import Foundation

enum NavigationFragments {
    private static let table: [UInt32] = (0...255).map {
        var value = UInt32($0)
        for _ in 0..<8 { value = value & 1 == 1 ? (value >> 1) ^ 0xedb8_8320 : value >> 1 }
        return value
    }

    static func crc32(_ data: Data) -> UInt32 {
        var value = UInt32.max
        for byte in data { value = (value >> 8) ^ table[Int(UInt8(truncatingIfNeeded: value) ^ byte)] }
        return ~value
    }

    static func split(_ data: Data, type: UInt32, header: [String: Any]) throws
        -> (crc: UInt32, fragments: [Message])
    {
        guard type == 0x68 || type == 0x3c else { throw WireError.unsupported }
        guard data.count >= (type == 0x68 ? 9 : 1) else { throw WireError.malformed }
        guard data.count <= (type == 0x68 ? 65536 : 131072) else { throw WireError.tooLarge }
        let size = 4096
        let count = (data.count + size - 1) / size
        var fields = header
        fields["total_len"] = data.count
        fields["fragment_count"] = count
        let crc = crc32(data)
        fields["crc32"] = crc
        let fragments = try (0..<count).map { index in
            let offset = index * size
            let fragment = Data(data.dropFirst(offset).prefix(size))
            fields["fragment_index"] = index
            fields["fragment_offset"] = offset
            fields["fragment_len"] = fragment.count
            return try Message(type: type, object: fields, data: fragment)
        }
        return (crc, fragments)
    }
}

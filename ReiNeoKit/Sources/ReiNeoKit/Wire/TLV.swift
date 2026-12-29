import Foundation

struct TLV: Equatable {
    let tag: UInt8
    let value: Data

    init(_ tag: UInt8, _ bytes: some Sequence<UInt8>) {
        self.tag = tag
        value = Data(bytes)
    }

    var encoded: Data {
        var bytes = Data([tag])
        bytes.appendBE(UInt16(value.count))
        bytes.append(value)
        return bytes
    }

    static func parse(_ bytes: Data) throws -> [TLV] {
        var fields: [TLV] = []
        var data = bytes
        while !data.isEmpty {
            let header = try data.take(3)
            let size = Int(header.word(at: header.startIndex + 1))
            let value = try data.take(size)
            fields.append(TLV(header[header.startIndex], value))
        }
        return fields
    }
}

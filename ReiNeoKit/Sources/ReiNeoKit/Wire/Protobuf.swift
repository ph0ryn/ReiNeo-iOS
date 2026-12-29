import Foundation

/// Singular reads use the last value. Repeated messages preserve their original order.
/// Unknown fixed-width fields are skipped according to the protobuf wire type.
struct Protobuf {
    private enum Field {
        case integer(UInt64)
        case bytes(Data)
        case skipped
    }
    private var fields: [Int: Field] = [:]
    private var previous: [Int: [Field]] = [:]
    let fieldCount: Int

    init(_ bytes: Data) throws {
        var buffer = bytes
        var count = 0
        while !buffer.isEmpty {
            let key = try buffer.varint()
            guard key >= 8, key <= UInt32.max else { throw WireError.malformed }
            let field = Int(key >> 3)
            if let current = fields[field] { previous[field, default: []].append(current) }
            switch key & 7 {
            case 0: fields[field] = .integer(try buffer.varint())
            case 1:
                _ = try buffer.take(8)
                fields[field] = .skipped
            case 2:
                guard let length = Int(exactly: try buffer.varint()) else { throw WireError.tooLarge }
                fields[field] = .bytes(Data(try buffer.take(length)))
            case 5:
                _ = try buffer.take(4)
                fields[field] = .skipped
            default: throw WireError.unsupported
            }
            count += 1
        }
        fieldCount = count
    }

    var onlyField: Int? { fieldCount == 1 ? fields.keys.first : nil }

    func messages(_ number: Int) throws -> [Protobuf] {
        guard let current = fields[number] else { return [] }
        return try ((previous[number] ?? []) + [current]).map { field in
            guard case .bytes(let data) = field else { throw WireError.malformed }
            return try Protobuf(data)
        }
    }

    func stringOrNumber(_ number: Int) throws -> String {
        if case .integer(let value) = fields[number] { return String(value) }
        return try text(number)
    }

    func containsOnlySingularFields(in range: ClosedRange<Int>) -> Bool {
        fieldCount == fields.count && fields.keys.allSatisfy(range.contains)
    }

    func unsigned<T: UnsignedInteger>(_ number: Int, as type: T.Type = T.self) throws -> T {
        guard let field = fields[number] else { return 0 }
        guard case .integer(let raw) = field, let value = T(exactly: raw) else { throw WireError.malformed }
        return value
    }

    func bytes(_ number: Int) throws -> Data {
        guard let field = fields[number] else { return Data() }
        guard case .bytes(let bytes) = field else { throw WireError.malformed }
        return bytes
    }

    func text(_ number: Int) throws -> String {
        guard let string = String(data: try bytes(number), encoding: .utf8) else { throw WireError.malformed }
        return string
    }
}

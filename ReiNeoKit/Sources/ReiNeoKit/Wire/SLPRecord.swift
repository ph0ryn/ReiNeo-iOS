import Foundation

struct SLPRecord: Equatable, Sendable {
    enum Kind: UInt8, Sendable { case request = 1, response, event, cancel }
    enum Lane: UInt8, Sendable, CaseIterable { case control, realtime, bulk }

    struct Fragment: Equatable, Sendable {
        let identity: UInt32
        let total: UInt32
        let offset: UInt32
    }

    let kind: Kind
    let lane: Lane
    let opcode: UInt16
    let request: UInt32
    var session: UInt32 = 0
    var scope: UInt32 = 0
    var status: UInt32 = 0
    var fragment: Fragment?
    var body = Data()
    var encodedSize: Int { (fragment == nil ? 32 : 44) + body.count }

    private static let magic = Data("SLP2".utf8)

    func validate() throws {
        guard body.count <= 1_048_576 else { throw WireError.tooLarge }
        if let fragment {
            guard !body.isEmpty, fragment.total <= 1_048_576, fragment.offset < fragment.total,
                  body.count <= fragment.total - fragment.offset else { throw WireError.malformed }
        }
    }

    func encoded() throws -> Data {
        try validate()
        var bytes = Self.magic
        bytes.appendLE(UInt16(fragment == nil ? 32 : 44))
        bytes.append(kind.rawValue)
        bytes.append(lane.rawValue)
        bytes.appendLE(opcode)
        bytes.appendLE(UInt16(fragment == nil ? 0 : 1))
        for value in [request, session, scope, UInt32(body.count), status] { bytes.appendLE(value) }
        if let fragment {
            bytes.appendLE(fragment.identity)
            bytes.appendLE(fragment.total)
            bytes.appendLE(fragment.offset)
        }
        bytes.append(body)
        return bytes
    }

    func split(maximum: Int, identity: UInt32) throws -> [SLPRecord] {
        try validate()
        guard fragment == nil else { throw WireError.malformed }
        if encodedSize <= maximum { return [self] }
        guard maximum > 44 else { throw WireError.tooLarge }
        let count = maximum - 44
        return stride(from: 0, to: body.count, by: count).map { offset in
            var part = self
            part.fragment = Fragment(identity: identity, total: UInt32(body.count), offset: UInt32(offset))
            part.body = Data(body.dropFirst(offset).prefix(count))
            return part
        }
    }
}

extension SLPRecord {
    init(decoding bytes: Data) throws {
        var input = bytes
        guard try input.take(4) == Self.magic else { throw WireError.malformed }
        let header = try input.little(UInt16.self)
        guard let kind = Kind(rawValue: try input.little()), let lane = Lane(rawValue: try input.little()) else {
            throw WireError.unsupported
        }
        let opcode = try input.little(UInt16.self)
        let flag = try input.little(UInt16.self)
        guard (header == 32 && flag == 0) || (header == 44 && flag == 1) else { throw WireError.malformed }
        try self.init(kind: kind, lane: lane, opcode: opcode, request: input.little(),
                      session: input.little(), scope: input.little())
        let size = try input.little(UInt32.self)
        status = try input.little()
        if flag == 1 {
            fragment = try Fragment(identity: input.little(), total: input.little(), offset: input.little())
        }
        guard input.count == size else { throw WireError.malformed }
        body = Data(input)
        try validate()
    }
}

struct SLPAssembly {
    private struct Partial {
        let header: SLPRecord
        let total: UInt32
        let created = ContinuousClock.now
        var chunks: [UInt32:Data] = [:]
        var received = 0
    }
    private var pending: [UInt32: Partial] = [:]

    mutating func receive(_ record: SLPRecord) throws -> SLPRecord? {
        try record.validate()
        guard let part = record.fragment else { return record }
        pending = pending.filter { $0.value.created.duration(to: .now) < .seconds(30) }
        var header = record
        header.body = Data()
        header.fragment = nil
        let id = part.identity
        let previous = pending.removeValue(forKey: id)
        guard pending.count < 8 else { throw WireError.tooLarge }
        var partial = previous ?? Partial(header: header, total: part.total)
        guard partial.header == header, partial.total == part.total else { throw WireError.malformed }
        if let chunk = partial.chunks[part.offset] {
            guard chunk == record.body else { throw WireError.malformed }
        } else {
            guard partial.chunks.count < 8192 else { throw WireError.tooLarge }
            partial.chunks[part.offset] = record.body
            partial.received += record.body.count
        }
        guard partial.received >= part.total else {
            pending[id] = partial
            return nil
        }
        guard partial.received == part.total else { throw WireError.malformed }
        for (offset, data) in partial.chunks.sorted(by: { $0.key < $1.key }) {
            guard header.body.count == offset else { throw WireError.malformed }
            header.body.append(data)
        }
        return header
    }
}

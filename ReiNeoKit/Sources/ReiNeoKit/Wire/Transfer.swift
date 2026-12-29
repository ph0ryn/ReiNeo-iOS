import CryptoKit
import Foundation

enum Transfer: Equatable, Sendable {
    struct Info: Equatable, Sendable {
        let id: String
        let name: String
        let size: UInt64
        let md5: String
        let bus: UInt32
    }

    struct Chunk: Equatable, Sendable {
        let id: String
        let number: UInt32
        let offset: UInt64
        let size: UInt32
    }

    case offer(Info)
    case ack(String)
    case request(Chunk)
    case data(Chunk, Data)
    case done(String, error: String?)
    case cancel(String, String)

    var id: String {
        switch self {
        case .offer(let file): file.id
        case .request(let range), .data(let range, _): range.id
        case .ack(let id), .done(let id, _), .cancel(let id, _): id
        }
    }

    init(decoding data: Data) throws {
        let root = try Protobuf(data)
        guard let kind = root.onlyField else { throw WireError.malformed }
        let body = try Protobuf(root.bytes(kind))
        let id = try body.text(1)
        guard !id.isEmpty else { throw WireError.malformed }
        switch kind {
        case 1:
            self = .offer(
                try Info(
                    id: id, name: body.text(2), size: body.unsigned(3),
                    md5: body.text(4), bus: body.unsigned(5)))
        case 2: self = .ack(id)
        case 3, 4:
            let spec = try Chunk(id: id, number: body.unsigned(2), offset: body.unsigned(3), size: body.unsigned(4))
            guard spec.size > 0 else { throw WireError.malformed }
            if kind == 3 {
                self = .request(spec)
                return
            }
            let bytes = try body.bytes(5)
            guard bytes.count == spec.size else { throw WireError.malformed }
            self = .data(spec, bytes)
        case 5:
            switch try body.unsigned(2, as: UInt32.self) {
            case 0: self = .done(id, error: nil)
            case 1: self = .done(id, error: try body.text(3))
            default: throw WireError.unsupported
            }
        case 6: self = .cancel(id, try body.text(2))
        default: throw WireError.unsupported
        }
    }

    func encoded() throws -> Data {
        guard !id.isEmpty else { throw WireError.malformed }
        var body = Data()
        body.blob(1, Data(id.utf8))
        let field: UInt64
        switch self {
        case .offer(let file):
            field = 1
            body.blob(2, Data(file.name.utf8))
            body.integer(3, file.size)
            body.blob(4, Data(file.md5.utf8))
            body.integer(5, file.bus)
        case .ack: field = 2
        case .request(let request), .data(let request, _):
            guard request.size > 0 else { throw WireError.malformed }
            body.integer(2, request.number)
            body.integer(3, request.offset)
            body.integer(4, request.size)
            if case .data(_, let bytes) = self {
                guard bytes.count == request.size else { throw WireError.malformed }
                field = 4
                body.blob(5, bytes)
            } else {
                field = 3
            }
        case .done(_, let error):
            field = 5
            if let error {
                body.integer(2, UInt32(1))
                body.blob(3, Data(error.utf8))
            }
        case .cancel(_, let reason):
            field = 6
            body.blob(2, Data(reason.utf8))
        }
        var result = Data()
        result.blob(field, body)
        guard result.count <= 65531 else { throw WireError.tooLarge }
        return result
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    /// The file exchange protocol uses this only as a content checksum.
    var fileChecksum: String { Data(Insecure.MD5.hash(data: self)).hex }
}

struct FileReceiver {
    let file: Transfer.Info
    private let chunkSize: UInt32
    private var data = Data()
    private(set) var verified: Data?
    private(set) var completion: Transfer?

    init(_ file: Transfer.Info, chunkSize: UInt32 = 4096) throws {
        guard file.size > 0, file.size <= 32 * 1024 * 1024,
            !file.id.isEmpty, file.md5.count == 32, file.md5.allSatisfy(\.isHexDigit),
            (1...51200).contains(chunkSize)
        else { throw WireError.malformed }
        self.file = file
        self.chunkSize = chunkSize
    }

    var count: Int { data.count }

    var next: Transfer {
        if let completion { return completion }
        let remaining = file.size - UInt64(count)
        let size = UInt32(min(remaining, UInt64(chunkSize)))
        return .request(.init(id: file.id, number: 0, offset: UInt64(count), size: size))
    }

    mutating func receive(_ spec: Transfer.Chunk, bytes: Data) throws -> Transfer {
        guard spec.id == file.id, spec.size == bytes.count, !bytes.isEmpty, spec.offset < file.size,
            UInt64(spec.size) <= file.size - spec.offset
        else { throw WireError.malformed }
        let offset = Int(spec.offset)
        if offset < count {
            guard offset + bytes.count <= count, data[offset..<offset + bytes.count] == bytes else {
                throw WireError.malformed
            }
            return next
        }
        // Some glasses mark the final response as chunk 1 even when we requested 0.
        guard case .request(let requested) = next, requested.offset == spec.offset,
            requested.size == spec.size,
            spec.number == requested.number || (spec.number == 1 && spec.offset + UInt64(spec.size) == file.size)
        else { throw WireError.malformed }
        data.append(bytes)
        if count == file.size {
            if data.fileChecksum == file.md5.lowercased() {
                verified = data
                completion = .done(file.id, error: nil)
            } else {
                completion = .done(file.id, error: "file md5 check failed")
            }
        }
        return next
    }
}

struct FileSender {
    let info: Transfer.Info
    private let data: Data

    init(id: String, filename: String, bus: UInt32, data: Data) throws {
        guard !id.isEmpty, !filename.isEmpty, !data.isEmpty else { throw WireError.malformed }
        self.data = Data(data)
        info = .init(id: id, name: filename, size: UInt64(data.count), md5: data.fileChecksum, bus: bus)
    }

    func answer(_ request: Transfer.Chunk) throws -> Transfer {
        guard request.id == info.id, request.offset < info.size, request.size > 0 else { throw WireError.malformed }
        let count = min(UInt64(request.size), info.size - request.offset)
        guard count <= 65531 else { throw WireError.tooLarge }
        let response = Transfer.Chunk(
            id: info.id, number: request.number, offset: request.offset, size: UInt32(count))
        return .data(response, Data(data.dropFirst(Int(request.offset)).prefix(Int(count))))
    }
}

/// The receiver chooses the order and may ask for the same range more than once.
struct FileUpload {
    let sender: FileSender
    private var ranges = RangeSet<UInt64>()
    private(set) var finished = false

    init(_ sender: FileSender) { self.sender = sender }

    var sent: UInt64 {
        ranges.ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
    }

    mutating func accept(_ packet: Transfer) throws -> Transfer? {
        guard sender.info.id == packet.id, !finished else { return nil }
        switch packet {
        case .ack: return nil
        case .request(let request):
            let response = try sender.answer(request)
            guard case .data(let range, _) = response else { throw WireError.malformed }
            ranges.insert(contentsOf: range.offset..<(range.offset + UInt64(range.size)))
            return response
        case .done(_, nil):
            guard sent == sender.info.size else { throw WireError.malformed }
            finished = true
            return nil
        default: throw WireError.malformed
        }
    }
}

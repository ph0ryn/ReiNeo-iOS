import Foundation

enum WireError: Error, Equatable {
    case malformed, truncated, tooLarge, checksum, unsupported
}

extension Data {
    mutating func appendBE(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }

    func word(at index: Index) -> UInt16 {
        UInt16(self[index]) << 8 | UInt16(self[index + 1])
    }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, self.count >= count else { throw WireError.truncated }
        defer { removeFirst(count) }
        return prefix(count)
    }
}

struct Frame: Equatable, Sendable {
    let number: UInt16
    let bus: UInt8
    let payload: Data
    var needsAck = false
    var isAck = false
    var address: UInt8?
    var slice = Data()
    var reservedFlags: UInt8 = 0
    var acknowledgment: Self? {
        guard needsAck, !isAck else { return nil }
        return Self(number: number, bus: bus, payload: Data(), isAck: true)
    }

    static func checksum(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1
            }
        }
        return crc
    }

    func encode() throws -> Data {
        guard reservedFlags & ~0x1c == 0 else { throw WireError.malformed }
        let header = 4 + (address == nil ? 0 : 1) + slice.count
        guard slice.count <= 7, let count = UInt16(exactly: payload.count + header) else {
            throw WireError.tooLarge
        }
        var result = Data()
        result.reserveCapacity(Int(count) + 6)
        result.appendBE(isAck ? 0x55aa : 0xaa55)
        result.appendBE(count)
        result.appendBE(number)
        var flags = reservedFlags | UInt8(slice.count << 5)
        if needsAck { flags |= 1 }
        if address != nil { flags |= 2 }
        result.append(flags)
        if let address { result.append(address) }
        result.append(slice)
        result.append(bus)
        result.append(payload)
        result.appendBE(Self.checksum(result.dropFirst(4)))
        return result
    }
}

struct FrameDecoder {
    struct Piece {
        let result: Result<Frame, WireError>
        var length: Int
    }

    private var buffer = Data()
    private var lastFragment: ContinuousClock.Instant?

    mutating func append(_ bytes: Data, now: ContinuousClock.Instant = .now) -> [Result<Frame, WireError>] {
        pieces(bytes, now: now).map(\.result)
    }

    mutating func pieces(_ bytes: Data, now: ContinuousClock.Instant = .now) -> [Piece] {
        guard !bytes.isEmpty else { return [] }
        var results: [Piece] = []
        if let lastFragment, now - lastFragment >= .seconds(30), !buffer.isEmpty {
            results.append(Piece(result: .failure(.truncated), length: buffer.count))
            buffer.removeAll()
        }
        lastFragment = now
        buffer.append(bytes)
        func malformed(_ count: Int) {
            if results.last?.result == .failure(.malformed) {
                results[results.count - 1].length += count
            } else {
                results.append(Piece(result: .failure(.malformed), length: count))
            }
        }
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let magic = buffer.word(at: start)
            guard magic == 0xaa55 || magic == 0x55aa else {
                buffer.removeFirst()
                malformed(1)
                continue
            }
            let size = Int(buffer.word(at: start + 2))
            guard size >= 4 else {
                malformed(2)
                buffer.removeFirst(2)
                continue
            }
            guard buffer.count >= size + 6 else { break }
            defer { buffer.removeFirst(size + 6) }
            let body = buffer[start + 4..<start + 4 + size]
            guard Frame.checksum(body) == buffer.word(at: body.endIndex) else {
                results.append(Piece(result: .failure(.checksum), length: size + 6))
                continue
            }
            let flags = buffer[start + 6]
            let slice = start + 7 + Int((flags & 2) >> 1)
            let bus = slice + Int(flags >> 5)
            guard bus < body.endIndex else {
                malformed(size + 6)
                continue
            }
            results.append(
                Piece(
                    result: .success(
                        Frame(
                            number: body.word(at: body.startIndex), bus: body[bus],
                            payload: Data(body[(bus + 1)...]), needsAck: flags & 1 != 0, isAck: magic == 0x55aa,
                            address: flags & 2 == 0 ? nil : body[start + 7],
                            slice: Data(body[slice..<bus]), reservedFlags: flags & 0x1c
                        )), length: size + 6))
        }
        return results
    }
}

import Compression
import Foundation

enum LogArchive {
    static let magic = Data([0x04, 0x22, 0x4d, 0x18])

    /// LZ4 framing is separate from Apple's buffer format. Only independent blocks
    /// without an external dictionary can be decoded by COMPRESSION_LZ4_RAW.
    static func decompress(_ bytes: Data, limit: Int) throws -> Data {
        guard !bytes.isEmpty, limit >= 0 else { throw WireError.malformed }
        var buffer = bytes
        var result = Data()
        var frames = 0
        while !buffer.isEmpty {
            try Task.checkCancellation()
            frames += 1
            guard frames <= 512 else { throw WireError.tooLarge }
            let frame = try decodeFrame(&buffer, limit: limit - result.count)
            result.append(frame)
        }
        return result
    }

    private static func decodeFrame(_ buffer: inout Data, limit: Int) throws -> Data {
        var result = Data()
        guard try buffer.take(4) == magic else { throw WireError.malformed }
        let header = buffer
        guard let flags = buffer.popFirst(), let descriptor = buffer.popFirst(),
            flags & 0xe3 == 0x60, descriptor & 0x8f == 0,
            (4...7).contains(descriptor >> 4)
        else { throw WireError.unsupported }
        let blockSize = 1 << (16 + 2 * Int((descriptor >> 4) - 4))
        var expected: UInt64?
        if flags & 8 != 0 {
            let size = try buffer.littleEndian(UInt64.self)
            guard size <= limit else { throw WireError.tooLarge }
            expected = size
        }
        let checksum = UInt8(truncatingIfNeeded: xxh32(header.prefix(header.count - buffer.count)) >> 8)
        guard buffer.popFirst() == checksum else { throw WireError.checksum }
        var scratch = Data(count: min(blockSize, limit) + 1)
        while true {
            let size = try buffer.littleEndian(UInt32.self)
            if size == 0 { break }
            let length = Int(size & 0x7fff_ffff)
            guard length <= blockSize else { throw WireError.tooLarge }
            let block = try buffer.take(length)
            if flags & 0x10 != 0 {
                guard try buffer.littleEndian(UInt32.self) == xxh32(block) else { throw WireError.checksum }
            }
            if size & 0x8000_0000 != 0 {
                guard block.count <= limit - result.count else { throw WireError.tooLarge }
                result.append(block)
            } else {
                let capacity = min(blockSize, limit - result.count) + 1
                let decoded = scratch.withUnsafeMutableBytes { dst in
                    block.withUnsafeBytes { src in
                        compression_decode_buffer(
                            dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                            src.bindMemory(to: UInt8.self).baseAddress!, length,
                            nil, COMPRESSION_LZ4_RAW)
                    }
                }
                guard decoded > 0 else { throw WireError.malformed }
                guard decoded < capacity else { throw WireError.tooLarge }
                result.append(scratch.prefix(decoded))
            }
        }
        if flags & 4 != 0 {
            guard try buffer.littleEndian(UInt32.self) == xxh32(result) else { throw WireError.checksum }
        }
        guard expected == nil || expected == UInt64(result.count) else { throw WireError.malformed }
        return result
    }

    // LZ4 frame header and optional block/content checksums use XXH32 with seed 0.
    private static func xxh32(_ data: Data) -> UInt32 {
        let p1: UInt32 = 0x9e37_79b1
        let p2: UInt32 = 0x85eb_ca77
        let p3: UInt32 = 0xc2b2_ae3d
        let p4: UInt32 = 0x27d4_eb2f
        let p5: UInt32 = 0x1656_67b1
        func rotate(_ value: UInt32, _ bits: Int) -> UInt32 { (value << bits) | (value >> (32 - bits)) }
        return data.withUnsafeBytes { bytes in
            var offset = 0
            func word() -> UInt32 {
                defer { offset += 4 }
                return UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
            func run(_ lane: UInt32) -> UInt32 { rotate(lane &+ (word() &* p2), 13) &* p1 }
            var result: UInt32 = p5
            if bytes.count >= 16 {
                var a = p1 &+ p2
                var b = p2
                var c: UInt32 = 0
                var d: UInt32 = 0 &- p1
                while offset <= bytes.count - 16 {
                    a = run(a)
                    b = run(b)
                    c = run(c)
                    d = run(d)
                }
                result = rotate(a, 1) &+ rotate(b, 7) &+ rotate(c, 12) &+ rotate(d, 18)
            }
            result &+= UInt32(truncatingIfNeeded: bytes.count)
            while offset <= bytes.count - 4 {
                result = rotate(result &+ (word() &* p3), 17) &* p4
            }
            while offset < bytes.count {
                result = rotate(result &+ (UInt32(bytes[offset]) &* p5), 11) &* p1
                offset += 1
            }
            result = (result ^ (result >> 15)) &* p2
            result = (result ^ (result >> 13)) &* p3
            return result ^ (result >> 16)
        }
    }
}

extension Data {
    fileprivate mutating func littleEndian<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let bytes = try take(MemoryLayout<T>.size)
        return T(littleEndian: bytes.withUnsafeBytes { $0.loadUnaligned(as: T.self) })
    }
}

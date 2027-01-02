import Foundation
import zlib

/// Nothing from the archive is written to disk. Only a complete, verified package can serve slices.
struct FirmwarePackage: Sendable {
    let manifest: String
    private let files: [String: Data]
    var payloadSize: Int { files.values.reduce(0) { $0 + $1.count } }

    init(_ bytes: Data, release: FirmwareRelease) throws {
        guard bytes.count == release.size, bytes.fileChecksum == release.checksum else { throw WireError.checksum }
        var files = try FirmwareZIP.unpack(bytes)
        guard let raw = files.removeValue(forKey: "OtaFileInfo.json"),
            let manifest = String(data: raw, encoding: .utf8),
            Message(type: 6, text: manifest).encoded.count <= 65531,
            let list = try JSONSerialization.jsonObject(with: raw) as? [[String: Any]],
            !list.isEmpty, list.count == files.count
        else { throw WireError.malformed }
        var remaining = Set(files.keys)
        for item in list {
            try Task.checkCancellation()
            guard let name = item["Name"] as? String, remaining.remove(name) != nil, let data = files[name],
                item.integer("Size") == data.count, let checksum = item["Md5"] as? String,
                data.fileChecksum == checksum.lowercased()
            else { throw WireError.checksum }
        }
        self.manifest = manifest
        self.files = files
    }

    func slice(name: String, start: Int, size: Int) throws -> Data {
        guard let data = files[name], start >= 0, start < data.count, size > 0 else { throw WireError.malformed }
        let length = min(size, data.count - start)
        guard length <= 65531 else { throw WireError.tooLarge }
        return Data(data.dropFirst(start).prefix(length))
    }
}

/// Single-disk ZIP with stored or raw DEFLATE entries, as used by the Strix OS file manifest.
/// Compare both sets of headers before accepting each file (ZIP APPNOTE 4.3.7, 4.3.12, 4.3.16).
private enum FirmwareZIP {
    static func unpack(_ bytes: Data) throws -> [String: Data] {
        var footer = bytes.suffix(22)
        guard try footer.little(UInt32.self) == 0x06054b50, try footer.little(UInt32.self) == 0 else {
            throw WireError.malformed
        }
        let count = try footer.little(UInt16.self)
        guard (2...512).contains(count), try footer.little(UInt16.self) == count else { throw WireError.malformed }
        let length = try Int(footer.little(UInt32.self))
        let offset = try Int(footer.little(UInt32.self))
        guard try footer.little(UInt16.self) == 0, offset + length == bytes.count - 22 else {
            throw WireError.malformed
        }
        var entries = bytes.prefix(offset)
        var directory = bytes.dropFirst(offset).prefix(length)
        var files: [String: Data] = [:]
        var remaining = 128 * 1024 * 1024
        for _ in 0..<count {
            try Task.checkCancellation()
            let position = offset - entries.count
            guard try directory.little(UInt32.self) == 0x02014b50, try entries.little(UInt32.self) == 0x04034b50
            else { throw WireError.malformed }
            _ = try directory.take(2) // Creator version
            var header = try directory.take(24)
            guard try entries.take(24) == header else { throw WireError.malformed }
            _ = try header.take(2) // Extractor version
            let flags = try header.little(UInt16.self)
            let method = try header.little(UInt16.self)
            guard flags & ~0x0800 == 0, method == 0 || method == 8 else { throw WireError.unsupported }
            _ = try header.take(4) // Modification time and date
            let expected = try header.little(UInt32.self)
            let packed = try Int(header.little(UInt32.self))
            let size = try Int(header.little(UInt32.self))
            let nameLength = try Int(header.little(UInt16.self))
            let localExtra = try Int(entries.little(UInt16.self))
            let extra = try Int(directory.little(UInt16.self))
            let comment = try Int(directory.little(UInt16.self))
            guard try directory.little(UInt16.self) == 0 else { throw WireError.unsupported }
            _ = try directory.take(2) // Internal attributes
            let kind = try directory.little(UInt32.self) >> 28
            guard kind == 0 || kind == 8, try directory.little(UInt32.self) == position,
                packed > 0, size > 0, size <= remaining, nameLength > 0
            else { throw WireError.malformed }
            let nameBytes = try directory.take(nameLength)
            guard try entries.take(nameLength) == nameBytes, let name = String(data: nameBytes, encoding: .ascii),
                name != ".", name != "..", name.allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }),
                files[name] == nil
            else { throw WireError.malformed }
            _ = try directory.take(extra + comment)
            _ = try entries.take(localExtra)
            let input = try entries.take(packed)
            let data = try method == 0 ? input : decompress(input, size: size)
            guard data.count == size, data.withUnsafeBytes({
                crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(size))
            }) == expected else { throw WireError.checksum }
            files[name] = data
            remaining -= size
        }
        guard entries.isEmpty, directory.isEmpty else { throw WireError.malformed }
        return files
    }

    private static func decompress(_ input: Data, size: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { throw WireError.unsupported }
        defer { inflateEnd(&stream) }
        var output = Data(count: size)
        try input.withUnsafeBytes { source in
            try output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = UInt32(input.count)
                stream.next_out = destination.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = UInt32(size)
                guard inflate(&stream, Z_FINISH) == Z_STREAM_END, stream.avail_in == 0, stream.avail_out == 0
                else { throw WireError.malformed }
            }
        }
        return output
    }
}

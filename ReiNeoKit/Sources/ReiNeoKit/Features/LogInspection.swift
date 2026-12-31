import Foundation

extension LogArchive {
    struct Inspection: Sendable {
        var records: [TraceRecord] = []
        var included = 0
        var excluded = 0

        mutating func count(included: Int = 0, excluded: Int = 0) throws {
            self.included += included
            self.excluded += excluded
            guard self.included + self.excluded <= 8192 else { throw WireError.tooLarge }
        }

        static func invalid(size: Int, connection: UUID?) -> Self {
            var result = Self(excluded: 1)
            if let connection {
                result.records.append(TraceRecord(
                    id: UUID(), time: .now, connection: connection, kind: .omitted,
                    text: "Unsupported or invalid diagnostic archive", size: size))
            }
            return result
        }
    }

    static func inspect(_ data: Data, connection: UUID?) throws -> Inspection {
        var reader = LogInspection(connection: connection)
        try reader.visit(data)
        return reader.result
    }
}

/// Parse regular entries in memory. No file names from a device are ever used as paths.
private struct LogInspection {
    let connection: UUID?
    let time = Date()
    var result = LogArchive.Inspection()
    var remaining = 32 * 1024 * 1024
    var entries = 0

    mutating func visit(_ data: Data, depth: Int = 0, name: String? = nil) throws {
        try Task.checkCancellation()
        entries += 1
        guard depth <= 6, entries <= 256 else { throw WireError.tooLarge }
        if data.starts(with: LogArchive.magic) {
            let expanded: Data
            do { expanded = try LogArchive.decompress(data, limit: remaining) } catch is WireError where depth > 0 {
                try append(
                    nil, text: "Unsupported or corrupt compressed entry", file: UUID(), offset: 0,
                    length: data.count)
                return
            }
            remaining -= expanded.count
            try visit(expanded, depth: depth + 1, name: name)
        } else if data.dropFirst(257).starts(with: "ustar".utf8) {
            try archive(data, depth: depth)
        } else if let name {
            try recordFile(data, name: name)
        } else {
            try append(nil, text: "Unrecognized diagnostic file", file: UUID(), offset: 0, length: data.count)
        }
    }

    private mutating func archive(_ data: Data, depth: Int) throws {
        var stream = data
        while !stream.isEmpty {
            let header = Data(try stream.take(512))
            if header.allSatisfy({ $0 == 0 }) {
                guard stream.allSatisfy({ $0 == 0 }) else { throw WireError.malformed }
                return
            }
            guard header[257..<262].elementsEqual("ustar".utf8) else { throw WireError.malformed }
            let expected = try octal(header[148..<156])
            let actual = header.enumerated().reduce(0) {
                $0 + ((148..<156).contains($1.offset) ? 32 : Int($1.element))
            }
            guard expected == actual else { throw WireError.checksum }
            let size = try octal(header[124..<136])
            let body = try stream.take(size)
            _ = try stream.take((512 - size % 512) % 512)
            guard size > 0 else { continue }
            guard header[156] == 0 || header[156] == 48 else {
                try append(nil, text: "Unsupported archive entry", file: UUID(), offset: 0, length: size)
                continue
            }
            let base = String(decoding: header.prefix(100).prefix(while: { $0 != 0 }), as: UTF8.self)
            let prefix = String(decoding: header[345..<500].prefix(while: { $0 != 0 }), as: UTF8.self)
            let full = prefix.isEmpty ? base : "\(prefix)/\(base)"
            let name = full.lowercased()
            let compressedLog =
                name.hasSuffix(".lz4") && name.contains("log") && body.starts(with: LogArchive.magic)
            let isLog = name.hasSuffix(".log") || name.hasSuffix(".txt") || compressedLog
            let isEvent = name.contains("rnevents") || name.hasSuffix(".rel") || name.hasSuffix(".dict")
            try visit(body, depth: depth + 1, name: isLog || isEvent ? full : nil)
        }
    }

    private mutating func recordFile(_ data: Data, name: String) throws {
        let chunkSize = 32 * 1024
        if connection == nil {
            try result.count(included: (data.count + chunkSize - 1) / chunkSize)
            return
        }
        let file = UUID()
        var offset = 0
        var rest = data
        while !rest.isEmpty {
            let slice = Data(rest.prefix(chunkSize))
            rest = rest.dropFirst(slice.count)
            try append(slice, text: name, file: file, offset: offset, length: slice.count)
            offset += slice.count
        }
    }

    private func octal(_ data: Data) throws -> Int {
        let string = String(decoding: data.prefix(while: { $0 != 0 }), as: UTF8.self).trimmingCharacters(
            in: .whitespaces)
        guard let value = Int(string, radix: 8), value >= 0 else { throw WireError.malformed }
        return value
    }

    private mutating func append(_ bytes: Data?, text: String, file: UUID, offset: Int, length: Int) throws
    {
        if bytes == nil { try result.count(excluded: 1) } else { try result.count(included: 1) }
        guard let connection else { return }
        result.records.append(
            TraceRecord(
                id: UUID(), time: time, connection: connection,
                kind: bytes == nil ? .omitted : .deviceLog, bytes: bytes, text: text, chunk: file, offset: offset,
                size: length))
    }
}

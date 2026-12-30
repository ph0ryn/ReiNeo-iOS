import Foundation

extension LogArchive {
    static func inspect(_ data: Data, connection: UUID) throws -> [TraceRecord] {
        var reader = LogInspection(connection: connection)
        try reader.visit(data)
        return reader.records
    }
}

/// Parse regular entries in memory. No file names from a device are ever used as paths.
private struct LogInspection {
    let connection: UUID
    let time = Date()
    var records: [TraceRecord] = []
    var remaining = 32 * 1024 * 1024
    var entries = 0

    mutating func visit(_ data: Data, depth: Int = 0, text: Bool = false) throws {
        try Task.checkCancellation()
        entries += 1
        guard depth <= 6, entries <= 256 else { throw WireError.tooLarge }
        if data.starts(with: LogArchive.magic) {
            let expanded: Data
            do { expanded = try LogArchive.decompress(data, limit: remaining) } catch is WireError where depth > 0 {
                try append(
                    nil, reason: "Unsupported or corrupt compressed entry", file: UUID(), offset: 0,
                    length: data.count)
                return
            }
            remaining -= expanded.count
            try visit(expanded, depth: depth + 1, text: text)
        } else if data.dropFirst(257).starts(with: "ustar".utf8) {
            try archive(data, depth: depth)
        } else if text {
            try inspectText(data)
        } else {
            try append(nil, reason: "Unrecognized diagnostic file", file: UUID(), offset: 0, length: data.count)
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
                try append(nil, reason: "Unsupported archive entry", file: UUID(), offset: 0, length: size)
                continue
            }
            let name = String(decoding: header.prefix(100).prefix(while: { $0 != 0 }), as: UTF8.self).lowercased()
            let compressedLog =
                name.hasSuffix(".lz4") && name.contains("log") && body.starts(with: LogArchive.magic)
            let plain =
                !TraceCapture.sensitive(name) && (name.hasSuffix(".log") || name.hasSuffix(".txt") || compressedLog)
            try visit(body, depth: depth + 1, text: plain)
        }
    }

    private func octal(_ data: Data) throws -> Int {
        let string = String(decoding: data.prefix(while: { $0 != 0 }), as: UTF8.self).trimmingCharacters(
            in: .whitespaces)
        guard let value = Int(string, radix: 8), value >= 0 else { throw WireError.malformed }
        return value
    }

    private mutating func inspectText(_ data: Data) throws {
        let file = UUID()
        var offset = 0
        var safe = Data()
        var hidden = 0
        var rest = data
        var privacy = DiagnosticPrivacy.clear
        while !rest.isEmpty {
            let end = rest.firstIndex(of: 10).map { $0 + 1 } ?? rest.endIndex
            let line = rest[..<end]
            rest = rest[end...]
            if !privacy.excludes(line) {
                if hidden > 0 {
                    try append(
                        nil, reason: "Private or invalid diagnostic lines", file: file, offset: offset - hidden,
                        length: hidden)
                    hidden = 0
                }
                if safe.count + line.count > 32 * 1024 {
                    try append(safe, file: file, offset: offset - safe.count, length: safe.count)
                    safe = Data()
                }
                safe.append(line)
            } else {
                if !safe.isEmpty {
                    try append(safe, file: file, offset: offset - safe.count, length: safe.count)
                    safe = Data()
                }
                hidden += line.count
            }
            offset += line.count
        }
        if hidden > 0 {
            try append(
                nil, reason: "Private or invalid diagnostic lines", file: file, offset: offset - hidden,
                length: hidden)
        }
        if !safe.isEmpty { try append(safe, file: file, offset: offset - safe.count, length: safe.count) }
    }

    private mutating func append(_ bytes: Data?, reason: String? = nil, file: UUID, offset: Int, length: Int) throws
    {
        guard records.count < 8192 else { throw WireError.tooLarge }
        records.append(
            TraceRecord(
                id: UUID(), time: time, connection: connection,
                kind: bytes == nil ? .omitted : .deviceLog, bytes: bytes, text: reason, chunk: file, offset: offset,
                size: length))
    }
}

/// State is confined to one archive member. Count omitted bytes before decoding the next line.
private enum DiagnosticPrivacy {
    case clear, awaitingValue, delimited(depth: Int, quote: Character?), privateKey

    mutating func excludes(_ line: Data) -> Bool {
        guard line.count <= 32 * 1024, !line.contains(0), let text = String(data: line, encoding: .utf8)
        else { return true }
        switch self {
        case .clear:
            guard TraceCapture.sensitive(text) else { return false }
        case .awaitingValue: break
        case .delimited(let depth, let quote):
            readDelimited(text[...], depth: depth, quote: quote)
            return true
        case .privateKey:
            if text.contains("-----END "), text.contains("PRIVATE KEY-----") { self = .clear }
            return true
        }

        let field = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = Self.value(in: field)
        let scheme = field.split(whereSeparator: { $0 == ":" || $0.isWhitespace }).last?.lowercased()
        if field.contains("-----BEGIN "), field.contains("PRIVATE KEY-----") {
            self = .privateKey
        } else if value.isEmpty || field.hasSuffix(":") || scheme == "bearer" || scheme == "basic" {
            self = .awaitingValue
        } else {
            readDelimited(value)
        }
        return true
    }

    // A timestamp or a log prefix may itself contain ':' or '='.
    private static func value(in field: String) -> Substring {
        var start = field.startIndex
        for i in field.indices where field[i] == ":" || field[i] == "=" {
            let name = field[start..<i]
            start = field.index(after: i)
            if i == field.startIndex || TraceCapture.sensitive(String(name)) {
                return field[start...].drop(while: \.isWhitespace)
            }
        }
        if TraceCapture.endsWithCredentialName(field[start...]) { return "" }
        return field[...]
    }

    private mutating func readDelimited(_ value: Substring, depth: Int = 0, quote: Character? = nil) {
        var depth = depth
        var quote = quote
        var escaped = false
        for character in value {
            if let closing = quote {
                if !escaped, character == closing { quote = nil }
                escaped = !escaped && character == "\\"
            } else {
                switch character {
                case "\"", "'": quote = character
                case "{", "[": depth += 1
                case "}", "]": depth -= 1
                default: break
                }
            }
            if depth <= 0, quote == nil {
                self = .clear
                return
            }
        }
        self = .delimited(depth: depth, quote: quote)
    }
}

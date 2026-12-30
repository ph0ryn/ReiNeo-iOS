import Foundation

/// A frame can span multiple GATT or stream callbacks, including callbacks that also
/// contain part of the next frame. Keep only the classified byte ranges of each callback.
struct TraceCapture {
    private struct Chunk {
        let id = UUID()
        let time: Date
        let data: Data
        var consumed = 0
    }
    let connection: UUID
    let link: Link
    let direction: TraceRecord.Kind
    private var decoder = FrameDecoder()
    private var pending: [Chunk] = []

    init(connection: UUID, link: Link, direction: TraceRecord.Kind) {
        self.connection = connection
        self.link = link
        self.direction = direction
    }

    mutating func append(_ bytes: Data, time: Date = .now) -> [TraceRecord] {
        guard !bytes.isEmpty else { return [] }
        pending.append(Chunk(time: time, data: Data(bytes)))
        let report = decoder.pieces(bytes)
        var records: [TraceRecord] = []
        for piece in report {
            switch piece.result {
            case .failure:
                records += consume(piece.length, reason: "Unrecognized frame")
            case .success(let frame):
                records += consume(piece.length, frame: frame, reason: Self.exclusion(frame))
            }
        }
        return records
    }

    mutating func finish() -> [TraceRecord] {
        decoder = FrameDecoder()
        let remaining = pending.reduce(0) { $0 + $1.data.count - $1.consumed }
        return consume(remaining, reason: "Incomplete frame")
    }

    private mutating func consume(_ length: Int, frame: Frame? = nil, reason: String?) -> [TraceRecord] {
        var left = length
        let frameID = frame == nil ? nil : UUID()
        let media = frame.map { message in
            if message.bus == 28 { return true }
            guard [13, 14, 19, 20, 23, 27, 29].contains(message.bus) else { return false }
            return (try? Message(decoding: message.payload).data.isEmpty) != true
        }
        var records: [TraceRecord] = []
        while left > 0 {
            let part = pending[0]
            let size = min(part.data.count - part.consumed, left)
            let data = reason == nil ? Data(part.data.dropFirst(part.consumed).prefix(size)) : nil
            let record = TraceRecord(
                id: UUID(), time: part.time, connection: connection,
                kind: reason == nil ? direction : .omitted, link: link, bytes: data, text: reason,
                chunk: part.id, frame: frameID, offset: part.consumed, size: size, bus: frame?.bus,
                sequence: frame?.number,
                acknowledgment: frame?.isAck, media: media)
            records.append(record)
            pending[0].consumed += size
            left -= size
            if pending[0].consumed == part.data.count { pending.removeFirst() }
        }
        return records
    }

    private static func exclusion(_ frame: Frame) -> String? {
        if frame.isAck { return frame.payload.isEmpty ? nil : "Unexpected acknowledgment body" }
        if frame.bus == 16 { return "Pairing or authentication" }
        guard let payload = try? Payload(bus: frame.bus, bytes: frame.payload) else { return "Invalid payload" }
        switch payload {
        case .message(let bus, let message):
            guard bus != 25 else { return "HTTP proxy credentials cannot be separated" }
            if bus == 22 {
                if [1, 5].contains(message.type) { return "Calendar event data" }
                if message.type == 16 {
                    guard let body = try? message.object(),
                        let items = body["dataList"] as? [[String: Any]],
                        items.allSatisfy({ $0.integer("eventType") == 1 })
                    else { return "Calendar event data" }
                }
            }
            if bus == 21 && ![3, 4, 0x12, 0x14, 0x15, 0x16, 0x17].contains(message.type) {
                return "Notification content may contain verification codes"
            }
            guard (try? Protobuf(frame.payload).containsOnlySingularFields(in: 1...6)) == true else {
                return "Unknown message fields"
            }
            if sensitive(message.text) && !(bus == 32 && publicRouteFields(message)) {
                return "Account or authentication data"
            }
            if !message.data.isEmpty && ![13, 14, 19, 20, 23, 27, 29].contains(bus) { return "Opaque payload" }
            return nil
        case .capabilities:
            return sensitive(String(decoding: frame.payload, as: UTF8.self)) ? "Private capability" : nil
        case .muse(.voice), .muse(.ready), .muse(.readyAck), .muse(.status), .muse(.enabled):
            return nil
        case .muse(.voiceText(_, _, _, _, let value)): return sensitive(value) ? "Private voice text" : nil
        case .muse: return "Muse credentials or tunnel data"
        case .transfer(_, .data): return "Unverified file contents"
        case .transfer(_, let transfer):
            if sensitive(transfer.id) { return "Private transfer ID" }
            switch transfer {
            case .offer(let file): return sensitive(file.name) ? "Private file name" : nil
            case .done(_, let error): return sensitive(error ?? "") ? "Private error" : nil
            case .cancel(_, let reason): return sensitive(reason) ? "Private error" : nil
            default: return nil
            }
        case .pairing, .developer, .opaque: return "Credentials cannot be separated"
        }
    }

    /// Navigation uses a per-walk UUID named "route_token". Exempt just that field in
    /// canonical navigation JSON and apply the normal credential check to everything else.
    private static func publicRouteFields(_ message: Message) -> Bool {
        guard [0x23, 0x24, 0x34, 0x3f].contains(message.type), message.data.isEmpty,
            var fields = try? message.object(), (try? Message.json(fields)) == message.text,
            let token = fields.removeValue(forKey: "route_token") as? String,
            UUID(uuidString: token) != nil, let sid = fields["sid"] as? String, UUID(uuidString: sid) != nil,
            let rest = try? Message.json(fields)
        else { return false }
        return !sensitive(rest)
    }

    static func sensitive(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        // Check the serialized message as well as escaped keys in nested JSON strings.
        if containsCredential(text) { return true }
        guard text.contains(#"\u"#) else { return false }
        return sensitiveJSON(text, depth: 0)
    }

    private static func sensitiveJSON(_ text: String, depth: Int) -> Bool {
        guard depth < 4,
            let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
        else { return true }
        var pending: [Any] = [object]
        while let fragment = pending.popLast() {
            if let map = fragment as? [String: Any] {
                if map.keys.contains(where: containsCredential) { return true }
                pending.append(contentsOf: map.values)
            } else if let array = fragment as? [Any] {
                pending.append(contentsOf: array)
            } else if let value = fragment as? String {
                if containsCredential(value) { return true }
                if value.contains(#"\u"#), sensitiveJSON(value, depth: depth + 1) { return true }
            }
        }
        return false
    }

    private static let credentialNames = [
        "token", "authorization", "password", "passcode", "appkey", "secret", "credential",
        "syncaccount", "syncuser", "cookie", "apikey", "privatekey", "authcode", "appcert", "bearer",
        "accesskey", "sessionkey", "clientkey", "presharedkey", "authkey", "sessioncookie",
    ]

    static func endsWithCredentialName(_ line: Substring) -> Bool {
        let name = line.lowercased().filter { $0.isLetter || $0.isNumber }
        return name.hasSuffix("credentials") || credentialNames.contains(where: name.hasSuffix)
    }

    private static func containsCredential(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("mgst_") { return true }
        let clean = lower.filter { $0.isLetter }
        return credentialNames.contains(where: clean.contains)
    }
}

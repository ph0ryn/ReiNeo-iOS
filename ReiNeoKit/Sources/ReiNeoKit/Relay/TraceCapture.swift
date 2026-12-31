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
        guard let payload = try? Payload(bus: frame.bus, bytes: frame.payload) else { return "Invalid payload" }
        switch payload {
        case .message(21, let message):
            return [3, 4, 0x12, 0x14, 0x15, 0x16, 0x17].contains(message.type) ? nil : "Notification content"
        case .message(22, let message):
            if [1, 5].contains(message.type) { return "Calendar event data" }
            if message.type == 16 {
                guard let body = try? message.object(),
                    let items = body["dataList"] as? [[String: Any]],
                    items.allSatisfy({ $0.integer("eventType") == 1 })
                else { return "Calendar event data" }
            }
            return nil
        case .muse(.open), .muse(.close), .muse(.opened), .muse(.data), .muse(.ack), .muse(.error),
            .muse(.reset), .muse(.config):
            return "Muse tunnel data"
        case .transfer(_, .data): return "Unverified file contents"
        default: return nil
        }
    }
}

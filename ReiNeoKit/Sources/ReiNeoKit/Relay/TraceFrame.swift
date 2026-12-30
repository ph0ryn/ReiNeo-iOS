#if os(macOS)
import Foundation

/// Metadata only. No user text, payload bytes or diagnostic messages enter this export.
package struct TraceFrame: Encodable {
    enum Result: String, Encodable { case verified, incomplete, invalid, omitted }

    let frame: UUID
    let connection: UUID
    let link: Link
    let kind: TraceRecord.Kind
    let time: Date
    var endTime: Date
    let bus: UInt8
    let sequence: UInt16
    let acknowledgment: Bool
    var size = 0
    var fragments = 0
    var result: Result = .incomplete
    var needsAck: Bool?
    var messageType: UInt32?
}

private struct FrameGroup {
    var summary: TraceFrame
    private var bytes = Data()

    init(_ item: TraceRecord) throws {
        guard let id = item.frame, let connection = item.connection, let link = item.link,
            let bus = item.bus, let sequence = item.sequence, let acknowledgment = item.acknowledgment,
            [.written, .received, .omitted].contains(item.kind)
        else { throw RelayError.invalidPacket }
        summary = TraceFrame(
            frame: id, connection: connection, link: link, kind: item.kind, time: item.time, endTime: item.time,
            bus: bus, sequence: sequence, acknowledgment: acknowledgment)
    }

    mutating func append(_ item: TraceRecord) throws {
        guard item.connection == summary.connection, item.link == summary.link, item.kind == summary.kind,
            item.bus == summary.bus, item.sequence == summary.sequence,
            item.acknowledgment == summary.acknowledgment, let size = item.size, size > 0,
            size <= Int(UInt16.max) + 6 - summary.size
        else { throw RelayError.invalidPacket }
        summary.endTime = item.time
        summary.size += size
        summary.fragments += 1
        if item.kind == .omitted {
            summary.result = .omitted
            return
        }
        guard let part = item.bytes, part.count == size else { throw RelayError.invalidPacket }
        bytes.append(part)
    }

    func finish() -> TraceFrame {
        guard summary.kind != .omitted else { return summary }
        var result = summary
        var decoder = FrameDecoder()
        let pieces = decoder.pieces(bytes)
        guard let first = pieces.first else { return result }
        guard pieces.count == 1, first.length == summary.size, case .success(let frame) = first.result,
            frame.bus == summary.bus, frame.number == summary.sequence, frame.isAck == summary.acknowledgment
        else {
            result.result = .invalid
            return result
        }
        result.result = .verified
        result.needsAck = frame.needsAck
        if !frame.isAck, case .message(_, let message) = try? Payload(bus: frame.bus, bytes: frame.payload) {
            result.messageType = message.type
        }
        return result
    }
}

extension MacArchive {
    /// TraceCapture emits all parts of one frame together. Receipts preserve that ordering on the Mac.
    package func enumerateFrames(bus: UInt8? = nil, _ visit: (TraceFrame) throws -> Void) throws {
        var group: FrameGroup?
        try enumerate { item in
            guard let frame = item.frame else { return }
            if group?.summary.frame != frame {
                if let previous = group { try visit(previous.finish()) }
                group = nil
                guard bus == nil || item.bus == bus else { return }
                group = try FrameGroup(item)
            }
            try group?.append(item)
        }
        if let group { try visit(group.finish()) }
    }
}
#endif

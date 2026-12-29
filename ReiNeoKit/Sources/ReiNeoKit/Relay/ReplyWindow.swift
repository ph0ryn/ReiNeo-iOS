import Foundation

/// With forwarding off, only a matching ACK and the first non-media reply for
/// each requested bus go to the console. Unrelated pushes stay on the phone.
struct ReplyWindow {
    private struct Request {
        let link: Link
        let bus: UInt8
        let number: UInt16
        let command: UUID
        let connection: UUID
        let until: Date
    }
    private var requests: [Request] = []
    private var decoders: [Link: FrameDecoder] = [:]

    mutating func open(_ request: RelayCommand) {
        requests.removeAll { $0.until < .now }
        for result in decoders[request.link, default: FrameDecoder()].append(request.bytes) {
            guard case .success(let frame) = result, !frame.isAck else { continue }
            requests.append(
                Request(
                    link: request.link, bus: frame.bus, number: frame.number, command: request.id,
                    connection: request.connection, until: request.issued.addingTimeInterval(10)))
        }
    }

    mutating func replies(to records: [TraceRecord]) -> [RelayMessage] {
        var messages: [RelayMessage] = []
        var matchedFrame: UUID?
        var selected: UUID?
        for part in records where part.kind == .received && part.media != true {
            if let selected, part.frame != nil, part.frame == matchedFrame {
                messages.append(.reply(selected, part))
                continue
            }
            guard
                let index = requests.firstIndex(where: {
                    $0.link == part.link && $0.connection == part.connection && $0.bus == part.bus
                        && $0.until >= part.time && (part.acknowledgment != true || $0.number == part.sequence)
                })
            else { continue }
            let match = requests[index]
            selected = match.command
            matchedFrame = part.frame
            messages.append(.reply(match.command, part))
            if part.acknowledgment != true { requests.remove(at: index) }
        }
        requests.removeAll { $0.until < .now }
        return messages
    }
}

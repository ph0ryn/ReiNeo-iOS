import Foundation

/// Bus 27 has its own application receipts, unrelated to transport acknowledgments.
/// ReiNeo has no linked Office Buddy agent and must not advertise one.
enum OfficeBuddy {
    enum Failure: Int {
        case notLinked = 6, invalidID = 9, noSpeech = 11
    }

    static func response(to message: Message) throws -> Message? {
        guard message.version == 1 else { throw WireError.unsupported }
        switch message.type {
        case 8:
            // These bytes belong to the task agent, never the AI assistant or the recorder.
            guard !message.data.isEmpty else { throw WireError.malformed }
            return nil
        case 16:
            guard try message.object().integer("error") != nil else { throw WireError.malformed }
            return nil
        case 3, 4, 5, 7: break
        default: throw WireError.unsupported
        }

        guard message.data.isEmpty else { throw WireError.malformed }
        let fields = try message.object()
        let session = fields.integer("sessionId")
        if fields["sessionId"] != nil && session == nil {
            return try receipt(.invalidID, session: nil)
        }
        if message.type == 5 {
            guard let control = fields.integer("control") else { throw WireError.malformed }
            guard control == 1 else { return nil }
            guard let session else { return try receipt(.invalidID, session: nil) }
            return try Message(
                type: 6,
                object: [
                    "sessionId": session, "text": "", "final": true, "error": Failure.notLinked.rawValue,
                ])
        }

        let event: Int?
        if let value = fields["eventId"], !(value is NSNull) {
            let digits = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if digits == "" {
                event = nil
            } else {
                guard let id = digits.flatMap(Int.init) ?? fields.integer("eventId"), id > 0 else {
                    return try receipt(.invalidID, session: session)
                }
                event = id
            }
        } else {
            event = nil
        }

        switch message.type {
        case 3:
            if let event { return try detail(.notLinked, event: event) }
            var list: [String: Any] = [
                "agent": "Office Buddy", "error": Failure.notLinked.rawValue,
                "listMode": fields.integer("listMode") == 2 ? 2 : 1,
                "tasks": [[String: Any]](), "hasMore": false,
            ]
            if let request = fields.integer("requestId"), request > 0 { list["requestId"] = request }
            return try Message(type: 1, object: list)
        case 4:
            return try receipt(.notLinked, session: session, event: event)
        case 7:
            guard let text = fields["text"] as? String else { throw WireError.malformed }
            let reason: Failure = text.contains(where: { $0.isLetter || $0.isNumber }) ? .notLinked : .noSpeech
            guard let event else { return try receipt(reason, session: session) }
            return try detail(reason, event: event, session: session, turn: fields["turnId"] as? String)
        default: throw WireError.unsupported
        }
    }

    private static func receipt(_ failure: Failure, session: Int?, event: Int? = nil) throws -> Message {
        var body: [String: Any] = ["error": failure.rawValue]
        body["sessionId"] = session
        body["eventId"] = event.map(String.init)
        return try Message(type: 16, object: body)
    }

    private static func detail(_ failure: Failure, event: Int, session: Int? = nil, turn: String? = nil) throws
        -> Message
    {
        var body: [String: Any] = [
            "error": failure.rawValue, "eventId": String(event), "status": 4, "title": "",
            "information": "", "confirmType": 1,
            "content": ["round": ["current": 1, "total": 1], "text": ""] as [String: Any],
        ]
        body["sessionId"] = session
        if let turn, !turn.isEmpty { body["turnId"] = turn }
        return try Message(type: 2, object: body)
    }
}

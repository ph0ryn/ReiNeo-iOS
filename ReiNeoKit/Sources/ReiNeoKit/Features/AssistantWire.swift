import Foundation

enum AssistantEvent: Equatable, Sendable {
    case prepare
    case wake(AudioFeature?)
    case audio(Data)
    case exit, next, ignored
    init(_ message: Message) throws {
        switch message.type {
        case 1:
            let json = try message.object()
            guard json["linkType"] == nil || json.integer("linkType") == 2 || json.integer("linkType") == 3 else {
                throw WireError.unsupported
            }
            switch json.integer("rc") {
            case 1: self = .prepare
            case 2, 3, 4, 5: self = .wake(nil)
            case 7:
                switch json.integer("mode") {
                case 1: self = .wake(.recording)
                case 2: self = .wake(.captions)
                case 3: self = .wake(.teleprompter)
                default: throw WireError.unsupported
                }
            default: throw WireError.unsupported
            }
        case 3:
            guard !message.data.isEmpty else { throw WireError.malformed }
            self = .audio(message.data)
        case 8: self = .exit
        case 11: self = .next
        default: self = .ignored
        }
    }
}

enum AssistantWire {
    static func control(_ type: UInt32, _ code: Int) throws -> Message {
        try Message(type: type, object: ["rc": code])
    }

    static func asr(_ value: String, final: Bool) throws -> Message {
        try Message(type: 5, object: ["text": value, "final": final])
    }

    static func answer(sid: String, round: String, question: String, text: String, final: Bool) throws -> Message {
        let body: [String: Any] = [
            "sid": sid, "round": round, "uuid": UUID().uuidString.lowercased(),
            "sub": "workflow", "vendor": "TongYi", "timestamp": Int(Date.now.timeIntervalSince1970),
            "query": question, "domain": "chat", "intent": "chat", "offline": false,
            "answer": ["text": text, "isFinal": final],
        ]
        let message = try Message(type: 32, object: body)
        guard message.encoded.count <= 65531 else { throw WireError.tooLarge }
        return message
    }

    static func exit(_ reason: Int, error: String? = nil) throws -> Message {
        var body: [String: Any] = ["rc": reason]
        if let error { body["errorMsg"] = error }
        return try Message(type: 7, object: body)
    }
}

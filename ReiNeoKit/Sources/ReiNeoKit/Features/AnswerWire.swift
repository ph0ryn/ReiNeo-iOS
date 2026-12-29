import Foundation

public enum PickupDirection: String, Codable, Sendable {
    case around, ahead
}

public struct AnswerSettings: Codable, Sendable, Equatable {
    public typealias Direction = PickupDirection
    public static let languages = [
        "en-US", "fr-FR", "de-DE", "es-ES", "it-IT", "zh-CN", "yue-CN", "ja-JP", "ko-KR", "pl-PL",
    ]
    public static let timeouts = [5, 8, 10]
    public var language: String
    public var direction: Direction
    public var timeout: Int
    public init(language: String, direction: Direction = .around, timeout: Int = 8) {
        self.language = language
        self.direction = direction
        self.timeout = timeout
    }
    var valid: Bool { Self.languages.contains(language) && Self.timeouts.contains(timeout) }
    fileprivate var json: [String: Any] {
        [
            "mode": "conversation", "direction": direction.rawValue, "source_language": language,
            "target_language": language, "save_audio": false,
        ]
    }
}

enum AnswerEvent: Sendable, Equatable {
    case start(String, Int)
    case result(String?, Int)
    case confirmation(String?, Bool)
    case pause(String)
    case resume(String)
    case stop(String)
    case sync(String, paused: Bool)
    case audio(String, Int, Data)
    case ignored

    init(_ message: Message) throws {
        guard [1, 2, 3, 4, 9, 11].contains(message.type) else {
            self = .ignored
            return
        }
        let json = try message.object()
        let sid = json["sid"] as? String
        if json["sid"] != nil, sid == nil { throw WireError.malformed }
        if let sid, sid.isEmpty || sid.utf8.count > 128 { throw WireError.malformed }
        switch message.type {
        case 1:
            guard let sid else { throw WireError.malformed }
            self = .start(sid, json["code"] as? Int ?? 0)
        case 2:
            guard let code = json["code"] as? Int else { throw WireError.malformed }
            self = .result(sid, code)
        case 3:
            guard let sid, let code = json["reason_code"] as? Int else { throw WireError.malformed }
            switch code {
            case 8, 12: self = .pause(sid)
            case 9, 13: self = .resume(sid)
            case 1...7, 14: self = .stop(sid)
            default: self = .ignored
            }
        case 4:
            guard let sid, let seq = json["seq"] as? Int, seq >= 0, !message.data.isEmpty else {
                throw WireError.malformed
            }
            self = .audio(sid, seq, message.data)
        case 9:
            guard json["confirm_type"] as? Int == 1, let value = json["status"] as? String,
                ["confirm", "cancel"].contains(value)
            else { throw WireError.malformed }
            self = .confirmation(sid, value == "confirm")
        case 11:
            guard let sid, let state = json["state"] as? String else { throw WireError.malformed }
            switch state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "idle": self = .sync(sid, paused: false)
            case "paused": self = .sync(sid, paused: true)
            default: self = .ignored
            }
        default: self = .ignored
        }
    }
}

enum AnswerWire {
    static func start(_ sid: String, settings: AnswerSettings) throws -> Message {
        guard settings.valid else { throw WireError.malformed }
        return try Message(
            type: 1, object: ["sid": sid, "trigger": 1, "force": false, "code": 0, "settings": settings.json])
    }

    static func result(_ sid: String, code: Int, settings: AnswerSettings) throws -> Message {
        var body: [String: Any] = ["sid": sid, "code": code]
        if code == 1 {
            guard settings.valid else { throw WireError.malformed }
            body["final_settings"] = settings.json
        }
        return try Message(type: 2, object: body)
    }

    static func confirm(_ sid: String, accepted: Bool) throws -> Message {
        try Message(type: 9, object: ["sid": sid, "confirm_type": 1, "status": accepted ? "confirm" : "cancel"])
    }

    static func display(_ sid: String?, seconds: Int) throws -> Message {
        guard AnswerSettings.timeouts.contains(seconds) else { throw WireError.malformed }
        var body: [String: Any] = ["settings": ["display_timeout_sec": seconds]]
        if let sid { body["sid"] = sid }
        return try Message(type: 10, object: body)
    }

    static func text(_ sid: String, _ part: AnswerPart) throws -> Message {
        var content: [String: Any] = ["source_transcript": part.question, "keyword_info": NSNull(), "label": 0]
        if !part.answer.isEmpty { content["target_translation"] = part.answer }
        if let segment = part.segment { content["segment_id"] = segment }
        return try Message(
            type: 5, object: ["sid": sid, "mode": 4, "status": part.final ? 1 : 0, "content": content])
    }
}

import Foundation

public struct CaptionSettings: Codable, Sendable, Equatable {
    public var source: String
    public var target: String
    public var bilingual: Bool
    public init(source: String = "en-US", target: String = "ja-JP", bilingual: Bool = true) {
        self.source = source
        self.target = target
        self.bilingual = bilingual
    }

    public var valid: Bool {
        source != target
            && [source, target].allSatisfy { code in
                (2...32).contains(code.utf8.count)
                    && code.utf8.allSatisfy {
                        (65...90).contains($0) || (97...122).contains($0) || $0 == 45
                    }
            }
    }

    fileprivate var json: [String: Any] {
        [
            "mode": bilingual ? "bilingual" : "classic", "source_language": source, "target_language": target,
            "direction": "omni_single", "save_audio": false, "language_pair_arrow": "one-way",
        ]
    }
}

enum CaptionEvent: Equatable, Sendable {
    case start(String)
    case result(String, Int)
    case pause(String)
    case resume(String)
    case stop(String)
    case audio(String, Int, Int?, Data)
    case ignored

    init(_ message: Message) throws {
        guard [1, 2, 3, 4, 11, 14, 24].contains(message.type) else {
            self = .ignored
            return
        }
        let json = try message.object()
        guard let sid = json["sid"] as? String, !sid.isEmpty, sid.utf8.count <= 128 else {
            throw WireError.malformed
        }
        switch message.type {
        case 1:
            guard json["trigger"] as? Int == 2, json["audio_source"] as? String != "phone" else {
                throw WireError.unsupported
            }
            self = .start(sid)
        case 2:
            guard let code = json["code"] as? Int else { throw WireError.malformed }
            self = .result(sid, code)
        case 3:
            guard let reason = json["reason_code"] as? Int else { throw WireError.malformed }
            switch reason {
            case 8, 12: self = .pause(sid)
            case 9, 13: self = .resume(sid)
            case 1...7, 10, 11, 14, 18: self = .stop(sid)
            default: self = .ignored
            }
        case 11:
            switch json["state"] as? String {
            case "paused": self = .pause(sid)
            case "idle": self = .stop(sid)
            default: self = .ignored
            }
        case 24: self = .resume(sid)
        case 4, 14:
            guard let seq = json["seq"] as? Int, seq >= 0, !message.data.isEmpty else { throw WireError.malformed }
            let revision = json["stream_revision"] as? Int
            guard message.type != 14 || (revision ?? -1) >= 0 else { throw WireError.malformed }
            self = .audio(sid, seq, revision, message.data)
        default: self = .ignored
        }
    }
}

enum CaptionWire {
    static var runtime: [String: Any] { ["shortcut_action": "pickup", "recent_source_languages": [String]()] }
    static func start(_ sid: String, settings: CaptionSettings) throws -> Message {
        guard settings.valid else { throw WireError.malformed }
        return try Message(
            type: 1,
            object: ["sid": sid, "trigger": 1, "version": 1, "settings": settings.json, "runtime": runtime])
    }

    static func startResponse(_ sid: String, code: Int, settings: CaptionSettings) throws -> Message {
        var body: [String: Any] = ["sid": sid, "code": code, "version": 1]
        if code == 1 {
            guard settings.valid else { throw WireError.malformed }
            body["currentStep"] = 1000
            body["stepSet"] = [1, 2, 3, 4, 5]
            body["final_settings"] = settings.json
            body["runtime"] = runtime
        }
        return try Message(type: 2, object: body)
    }

    static func control(_ sid: String, reason: Int) throws -> Message {
        try Message(type: 3, object: ["sid": sid, "reason_code": reason, "text": ""])
    }
}

public struct CaptionLine: Codable, Sendable, Equatable, Identifiable {
    public let round: String
    public let original: String
    public let translation: String
    public let final: Bool
    public var label: Int = 0
    public var id: String { "\(label)/\(round)" }
}

struct CaptionStream {
    let sid: String
    private(set) var revision: Int?
    private var sequence: Int?
    private var segments: [String: Int] = [:]
    private var confirmed: Set<String> = []
    private(set) var completed: [CaptionLine] = []

    init(sid: String) { self.sid = sid }

    mutating func accept(_ event: CaptionEvent) -> Data? {
        guard case .audio(sid, let next, let incoming, let bytes) = event else { return nil }
        if let revision {
            guard let incoming, incoming >= revision else { return nil }
        }
        if revision != incoming {
            sequence = nil
            revision = incoming
        }
        if let sequence, next <= sequence { return nil }
        sequence = next
        return bytes
    }

    mutating func render(_ line: CaptionLine, bilingual: Bool) throws -> Message? {
        guard !line.round.isEmpty, line.round.utf8.count <= 128, (0...1).contains(line.label),
            line.original.utf8.count <= 8192, line.translation.utf8.count <= 8192
        else { throw WireError.malformed }
        guard !confirmed.contains(line.id), !line.original.isEmpty || !line.translation.isEmpty else { return nil }
        let finished = line.final && !line.original.isEmpty && !line.translation.isEmpty
        var content: [String: Any] = [
            "source_transcript": line.original, "target_translation": line.translation,
            "label": line.label, "round_id": line.round,
        ]
        var json: [String: Any] = ["sid": sid, "mode": 1, "status": finished ? 1 : 0]
        if let revision { json["stream_revision"] = revision }
        if bilingual {
            if segments[line.id] == nil { segments[line.id] = segments.count + 1 }
            content["segment_id"] = segments[line.id]
            json["display_mode"] = 2
            json["mode_revision"] = 1
        } else {
            content["keyword_info"] = ""
        }
        json["content"] = content
        let type: UInt32 = revision == nil ? (bilingual ? 12 : 5) : (bilingual ? 16 : 15)
        let outgoing = try Message(type: type, object: json)
        guard outgoing.encoded.count <= 65531 else { throw WireError.tooLarge }
        if finished {
            completed.append(line)
            confirmed.insert(line.id)
        }
        return outgoing
    }
}

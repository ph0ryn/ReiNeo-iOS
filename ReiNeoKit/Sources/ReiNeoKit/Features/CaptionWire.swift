import Foundation

public struct CaptionSettings: Codable, Sendable, Equatable {
    public var source: String
    public var target: String
    public var bilingual: Bool
    public var interimText = true
    public var direction: PickupDirection = .around
    public let captionsOnly: Bool

    public init(source: String = "en-US", target: String = "ja-JP", bilingual: Bool = true) {
        self.source = source
        self.target = target
        self.bilingual = bilingual
        captionsOnly = false
    }

    public init(transcribing language: String, interimText: Bool = true) {
        source = language
        target = language
        bilingual = false
        self.interimText = interimText
        captionsOnly = true
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        source = try values.decode(String.self, forKey: .source)
        target = try values.decode(String.self, forKey: .target)
        bilingual = try values.decode(Bool.self, forKey: .bilingual)
        interimText = try values.decodeIfPresent(Bool.self, forKey: .interimText) ?? true
        direction = try values.decodeIfPresent(PickupDirection.self, forKey: .direction) ?? .around
        captionsOnly = try values.decodeIfPresent(Bool.self, forKey: .captionsOnly) ?? false
    }

    var business: CaptionBusiness { captionsOnly ? .transcription : .translation }
    var serviceMode: String { business.rawValue.uppercased() }

    public var valid: Bool {
        (captionsOnly ? source == target && !bilingual : source != target)
            && [source, target].allSatisfy { code in
                (2...32).contains(code.utf8.count)
                    && code.utf8.allSatisfy {
                        (65...90).contains($0) || (97...122).contains($0) || $0 == 45
                    }
            }
    }

    var json: [String: Any] {
        // The glasses require an empty target for captions. The voice service uses the source for both.
        var settings: [String: Any] = [
            "mode": captionsOnly ? "title" : (bilingual ? "bilingual" : "classic"),
            "source_language": source, "target_language": captionsOnly ? "" : target,
            "direction": direction == .around ? "omni_single" : "ahead", "save_audio": false,
        ]
        if !captionsOnly { settings["language_pair_arrow"] = "one-way" }
        return settings
    }
}

enum CaptionBusiness: String, Sendable {
    case translation, transcription

    static func requested(in json: [String: Any]) throws -> Self {
        let settings = try json.nested("settings")
        guard json["settings"] == nil || settings != nil else { throw WireError.malformed }
        let business = (json["business"] as? String).flatMap(Self.init)
        guard json["business"] == nil || business != nil else { throw WireError.unsupported }
        guard let mode = settings?["mode"] else { return business ?? .translation }
        let inferred: Self
        switch mode as? String {
        case "classic", "bilingual", "multi_classic", "multi_bilingual": inferred = .translation
        case "title", "transcription": inferred = .transcription
        default: throw WireError.unsupported
        }
        guard business == nil || business == inferred else { throw WireError.unsupported }
        return inferred
    }
}

enum CaptionEvent: Equatable, Sendable {
    case start(String, captionsOnly: Bool = false)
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
            guard json["trigger"] as? Int == 2,
                json["audio_source"] == nil || json["audio_source"] as? String == "glasses"
            else {
                throw WireError.unsupported
            }
            self = .start(sid, captionsOnly: try CaptionBusiness.requested(in: json) == .transcription)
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

    private static func startup(_ sid: String, settings: CaptionSettings) throws -> [String: Any] {
        guard settings.valid else { throw WireError.malformed }
        return [
            "sid": sid, "code": 1, "version": 1, "currentStep": 1000,
            "stepSet": settings.business.steps, "runtime": runtime,
        ]
    }

    static func start(_ sid: String, settings: CaptionSettings) throws -> Message {
        var body = try startup(sid, settings: settings)
        body["trigger"] = 1
        body["settings"] = settings.json
        return try Message(type: 1, object: body)
    }

    static func startResponse(_ sid: String, code: Int, settings: CaptionSettings) throws -> Message {
        guard code == 1 else {
            return try Message(type: 2, object: ["sid": sid, "code": code, "version": 1])
        }
        var body = try startup(sid, settings: settings)
        body["final_settings"] = settings.json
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

    func isComplete(captionsOnly: Bool) -> Bool {
        final && !original.isEmpty && (captionsOnly || !translation.isEmpty)
    }
}

struct CaptionStream {
    let sid: String
    private(set) var revision: Int?
    private(set) var packetCount = 0
    private var sequence: Int?
    private var segments: [String: Int] = [:]
    private var nextSegment = 1
    private(set) var confirmed: Set<String> = []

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
        packetCount += 1
        return bytes
    }

    mutating func render(_ line: CaptionLine, bilingual: Bool, captionsOnly: Bool = false) throws -> Message? {
        guard !line.round.isEmpty, line.round.utf8.count <= 128, (0...1).contains(line.label),
            line.original.utf8.count <= 8192, line.translation.utf8.count <= 8192
        else { throw WireError.malformed }
        guard !confirmed.contains(line.id), !line.original.isEmpty || !line.translation.isEmpty else { return nil }
        let finished = line.isComplete(captionsOnly: captionsOnly)
        var content: [String: Any] = [
            "source_transcript": line.original, "target_translation": line.translation,
            "label": line.label, "round_id": line.round,
        ]
        var json: [String: Any] = ["sid": sid, "mode": captionsOnly ? 3 : 1, "status": finished ? 1 : 0]
        if let revision { json["stream_revision"] = revision }
        let segmented = bilingual || captionsOnly
        if segmented {
            if segments[line.id] == nil {
                segments[line.id] = nextSegment
                nextSegment += 1
            }
            content["segment_id"] = segments[line.id]
            json["display_mode"] = captionsOnly ? 1 : 2
            json["mode_revision"] = 1
        } else {
            content["keyword_info"] = ""
        }
        json["content"] = content
        let type: UInt32 = revision == nil ? (segmented ? 12 : 5) : (segmented ? 16 : 15)
        let outgoing = try Message(type: type, object: json)
        guard outgoing.encoded.count <= 65531 else { throw WireError.tooLarge }
        if finished {
            segments[line.id] = nil
            confirmed.insert(line.id)
        }
        return outgoing
    }
}

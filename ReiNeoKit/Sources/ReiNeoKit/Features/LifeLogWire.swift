import Foundation

struct LifeLogAudio {
    struct Frame {
        let bytes: Data
        let activity: VoiceActivity?
    }

    let task: String?
    let frames: [Frame]

    init(_ message: Message) throws {
        guard [3, 163].contains(message.type), !message.data.isEmpty else { throw WireError.malformed }
        let body = message.text.isEmpty ? [:] : try message.object()
        task = body["taskId"] as? String
        guard body["taskId"] == nil || task != nil else { throw WireError.malformed }
        let data = message.data
        if message.type == 3 {
            frames = [Frame(bytes: data, activity: nil)]
            return
        }
        guard ["frameCount", "vpuMask", "vadMask", "mode"].contains(where: { body[$0] != nil }) else {
            frames = [Frame(bytes: data, activity: Self.flags(vpu: body.flag("vpu"), vad: body.flag("vad")))]
            return
        }
        let available = data.count / OpusBatch.size
        let declared = body["frameCount"] as? Int
        guard body["frameCount"] == nil || declared != nil else { throw WireError.malformed }
        let count = min(31, available, declared ?? available)
        guard count > 0 else { throw WireError.truncated }
        let vpu = body["vpuMask"] as? Int
        let vad = body["vadMask"] as? Int
        frames = (0..<count).map { index in
            let start = data.startIndex + index * OpusBatch.size
            let flag = 1 << index
            let activity = Self.flags(vpu: vpu.map { $0 & flag != 0 }, vad: vad.map { $0 & flag != 0 })
            return Frame(bytes: Data(data[start..<(start + OpusBatch.size)]), activity: activity)
        }
    }

    private static func flags(vpu: Bool?, vad: Bool?) -> VoiceActivity? {
        guard let vpu, let vad else { return nil }
        return VoiceActivity(vpu: vpu, vad: vad)
    }
}

enum LifeLogWire {
    static let idleTimeoutSeconds: UInt32 = 300

    static func guide() throws -> Message {
        try .command(20, "life_log_guide", value: 1)
    }

    static func change(_ enabled: Bool, delay: Int) throws -> Message {
        guard (1...60).contains(delay) else { throw WireError.malformed }
        return try .command(
            20, "life_log_switch", value: enabled ? 1 : 0,
            data: enabled ? Message.json(["delay": delay]) : "")
    }

    static func start(_ task: String) throws -> Message {
        try Message(type: 162, object: ["taskId": task, "idleTimeoutSec": idleTimeoutSeconds])
    }

    static func stop(started: Bool) throws -> Message {
        try Message(type: 166, object: ["rc": started ? 1 : 2])
    }

    static func viewing(_ visible: Bool) throws -> Message {
        try Message(type: 168, object: ["inRealtimePage": visible])
    }

    static func switchError(_ code: Int) -> String {
        switch code {
        case 1: "Turn on the glasses microphone for Life Log."
        case 2: "Open the temples before turning on Life Log."
        case 3: "Charge your glasses before turning on Life Log."
        default: "The glasses couldn’t change Life Log (code \(code))."
        }
    }
}

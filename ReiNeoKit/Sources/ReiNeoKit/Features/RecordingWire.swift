import Foundation

public struct RecordingInventory: Sendable, Equatable {
    public let total: Int
    public let pending: Bool
    public let bytes: Int64?

    init(_ message: Message) throws {
        let body = try message.object()
        let hasPending = body.flag("hasPendingData")
        guard message.type == 12, body.integer("action") == 2,
            let total = body.integer("total_items"), total >= 0,
            hasPending != nil || (total > 0 && body["hasPendingData"] == nil),
            let items = body["items"] as? [[String: Any]], items.count <= total
        else { throw WireError.malformed }
        self.total = total
        pending = total > 0 || hasPending == true
        var sum: Int64 = 0
        var ids = Set<String>()
        for item in items {
            guard let id = item["uuid"] as? String, !id.isEmpty, ids.insert(id).inserted,
                let length = item.integer("offlineSize"), length >= 0, Int64(length) <= Int64.max - sum
            else { throw WireError.malformed }
            sum += Int64(length)
        }
        bytes = items.count == total && (total > 0 || !pending) ? sum : nil
    }
}

struct RecordingStart: Sendable {
    let id: String
    let sid: String?
    let mode: Int?
    let result: Int?

    init() {
        id = UUID().uuidString.lowercased()
        sid = UUID().compact
        mode = 1
        result = nil
    }

    init(_ message: Message) throws {
        let body = try message.object()
        guard message.type == 1,
            let id = body["uuid"] as? String, !id.isEmpty, id.utf8.count <= 128,
            let action = body.integer("action"), action == 1 || action == 2,
            body["type"] == nil || body.integer("type") == 1
        else { throw WireError.malformed }
        self.id = id
        sid = body["sid"] as? String
        mode = body.integer("mode")
        result = action == 2 ? body.integer("code") : nil
        guard body["sid"] == nil || body["sid"] is NSNull || sid != nil,
            body["mode"] == nil || body["mode"] is NSNull || mode != nil,
            action == 1 || result != nil else { throw WireError.malformed }
    }

    func message(result: Int? = nil) throws -> Message {
        var body: [String: Any] = [
            "uuid": id, "version": "1.0", "type": 1, "action": result == nil ? 1 : 2, "code": result ?? 1,
        ]
        body["sid"] = sid
        body["mode"] = mode
        return try Message(type: 1, object: body)
    }
}

struct RecordingData {
    let id: String?
    let sid: String?
    private let live: Bool?

    init(_ message: Message) throws {
        guard message.type == 3 else { throw WireError.malformed }
        let body = message.text.isEmpty ? [:] : try message.object()
        id = body["uuid"] as? String
        sid = body["sid"] as? String
        guard body["uuid"] == nil || id != nil, body["sid"] == nil || sid != nil else {
            throw WireError.malformed
        }
        switch body["dataType"] {
        case nil, is NSNull: live = nil
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
            live = number == 1 || number == 3
        case let value as String:
            let code = Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
            live = code == 1 || code == 3
        default: live = false
        }
    }

    func isLive(pending: Bool) -> Bool { live ?? !pending }
}

enum RecordingWire {
    enum Control: UInt32 {
        case stop = 4, pause = 8, resume = 9, mark = 11

        func message(_ id: String, response: Bool = false, code: Int? = nil) throws -> Message {
            var body: [String: Any] = ["uuid": id, "action": response ? 2 : 1]
            if self != .resume { body["code"] = code ?? (self == .stop ? 2 : 1) }
            return try Message(type: rawValue, object: body)
        }
    }

    static func inventory() throws -> Message {
        try Message(type: 12, object: ["action": 1])
    }

    static func foreground(_ active: Bool, viewing: Bool) throws -> Message {
        try Message(type: 14, object: ["isAppForeground": active, "isInWaveformPage": viewing && active])
    }

    static func startError(_ code: Int) -> String {
        switch code {
        case 2, 15...19, 23...26: "Close the other app on your glasses before recording."
        case 3: "There isn’t enough space to record."
        case 4: "The glasses are too hot to record."
        case 5: "The glasses are too cold to record."
        case 6: "Charge your glasses before recording."
        case 7, 8, 14: "Open the temples and wake your glasses."
        case 9...13: "Your glasses aren’t ready to record yet."
        case 20: "Recording canceled on your glasses."
        case 21: "Allow microphone access on your glasses."
        case 22: "Turn off Focus before recording."
        default: "The glasses couldn’t start recording (code \(code))."
        }
    }

    static func stopError(_ code: Int) -> String? {
        switch code {
        case 1, 2: nil
        case 3: "Recording stopped because storage is full."
        case 4: "Recording reached the time limit."
        case 5, 6: "Recording stopped due to the temperature of the glasses."
        case 7: "Recording stopped because the battery is low."
        case 8...15, 21: "Recording stopped because the glasses became unavailable."
        case 16...20, 22: "A call interrupted recording."
        case 23, 25, 26, 29, 30: "Another app interrupted recording."
        case 24: "The accounts don’t match."
        case 27: "Microphone access was turned off."
        case 28: "Focus interrupted recording."
        case 32: "Muse interrupted recording."
        default: "The glasses stopped recording (code \(code))."
        }
    }
}

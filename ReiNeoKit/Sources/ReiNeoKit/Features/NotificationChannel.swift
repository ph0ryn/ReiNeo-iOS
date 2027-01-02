import Foundation

public struct NotificationChannel: Sendable, Equatable {
    public enum DisplayMode: Int, Sendable {
        case fixed = 0
        case dynamic = 1
    }

    public enum FixedDuration: Int, CaseIterable, Sendable {
        case five = 5
        case eight = 8
        case ten = 10
    }

    public enum Delivery: Int, Sendable {
        case idle = 0
        case showing = 1
        case notWorn = 2
        case focus = 3
        case appBusy = 4
        case sent = 5
        case received = 6
        case unconfirmed = 7
    }

    public private(set) var availability: Bool?
    public private(set) var pending: String?
    public private(set) var delivery: Delivery?
    public internal(set) var museEnabled: Bool?
    var recheckAfterReply = false
    var testReceipt: UInt16?
    private var testID: String?
    private var sequence = Int.random(in: 1...2_000_000_000)

    private mutating func next() -> String {
        sequence = (sequence + 1) % 2_147_483_647
        return String(sequence)
    }

    mutating func query() throws -> Message {
        let id = next()
        let message = try Message(type: 0x14, object: ["requestId": id])
        recheckAfterReply = false
        pending = id
        availability = nil
        return message
    }

    mutating func timeout(_ id: String) {
        guard pending == id else { return }
        pending = nil
    }

    static func settings(enabled: Bool, mode: DisplayMode, duration: FixedDuration) throws -> Message {
        try Message(
            type: 0x11,
            object: [
                "notification": enabled, "callNotification": false, "avoidDuplicate": false,
                "displayTimeMode": mode.rawValue, "displayTime": duration.rawValue,
                "intervalTime": 2, "filterUID": [String](),
            ])
    }

    static func display(_ enabled: Bool) throws -> Message {
        try Message(type: 0x12, object: ["notification": enabled])
    }

    mutating func requestDisplay(_ enabled: Bool) throws -> Message {
        let message = try Self.display(enabled)
        delivery = nil
        testID = nil
        testReceipt = nil
        return message
    }

    mutating func test(at date: Date = .now) throws -> Message {
        let id = next()
        testID = id
        delivery = .sent
        return try Message(
            type: 0x02,
            object: [
                "notificationUID": id, "appId": "dev.ph0ryn.ReiNeo", "appName": "ReiNeo",
                "title": "Test notification", "subtitle": "",
                "content": "Your glasses received this message from ReiNeo.",
                "timestamp": String(Int64(date.timeIntervalSince1970 * 1000)), "category": 5, "reply": false,
                "type": 1,
            ])
    }

    mutating func finishTestDelivery(_ number: UInt16, confirmed: Bool) {
        guard testReceipt == number else { return }
        testReceipt = nil
        delivery = confirmed ? .received : .unconfirmed
    }

    mutating func accept(_ message: Message) throws -> Bool? {
        guard [3, 0x12, 0x15].contains(message.type) else { return nil }
        let json = try message.object()
        func identifier(_ name: String) -> String? {
            if let id = json[name] as? NSNumber { return id.stringValue }
            return (json[name] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch message.type {
        case 3:
            guard let testID, identifier("notificationUID") == testID,
                let value = json["state"] as? Int, (0...4).contains(value)
            else { return nil }
            testReceipt = nil
            delivery = Delivery(rawValue: value)
        case 0x12:
            guard let enabled = json.flag("notification") else { throw WireError.malformed }
            return enabled
        case 0x15:
            guard let pending else { return nil }
            if let id = identifier("requestId"), !id.isEmpty, id != pending { return nil }
            guard let available = json.flag("available") else { throw WireError.malformed }
            availability = available
            self.pending = nil
        default: break
        }
        return nil
    }
}

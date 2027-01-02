import Foundation

/// Calendar identifiers, notes, URLs and attendees never go to the glasses.
struct Appointment: Sendable, Equatable {
    let title: String
    let location: String
    let start: Date
    let end: Date
    let allDay: Bool

    static func interval(from now: Date = .now, calendar: Calendar = .current) -> DateInterval? {
        let today = calendar.startOfDay(for: now)
        guard let end = calendar.date(byAdding: .day, value: 2, to: today) else { return nil }
        return DateInterval(start: now, end: end)
    }

    func overlaps(_ interval: DateInterval) -> Bool {
        start < end && start < interval.end && end > interval.start
    }

    func forGlasses(titles: Bool, locations: Bool) -> Self {
        Self(
            title: titles ? title : "Busy", location: locations ? location : "",
            start: start, end: end, allDay: allDay)
    }
}

public struct ScheduledItem: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let title: String?
    public let start: Date?
    public let end: Date?
    public let allDay: Bool?
    let location: String?
    let modified: Int64?
    let status: Int?
}

typealias ScheduleReader = GlassesEventReader<ScheduledItem>

extension ScheduledItem: GlassesEvent {
    static let eventType = 0

    init(id: Int64, fields: [String: Any]) throws {
        self.id = id
        title = fields["title"] as? String
        location = fields["location"] as? String
        status = fields.integer("status")
        modified = fields["lastModifiedTime"] as? Int64
        start = fields.integer("startTime").map { Date(timeIntervalSince1970: Double($0)) }
        end = fields.integer("endTime").map { Date(timeIntervalSince1970: Double($0)) }
        allDay = fields.flag("isAllDay")
    }
}

struct ScheduleShare {
    let packets: [Message]
    private let expected: [Int64: Appointment]
    var ids: Set<Int64> { Set(expected.keys) }

    static var authorization: Message {
        get throws {
            try Message(
                type: 9,
                object: ["eventType": 0, "authStatus": 1, "scheduleThirdPartyBindStatus": 0, "statusCode": 0])
        }
    }

    init(_ events: [Appointment], excluding existing: Set<Int64>, now: Date = .now, calendar: Calendar = .current)
        throws
    {
        guard let window = Appointment.interval(from: now, calendar: calendar) else { throw WireError.malformed }
        let metadataTime = Int64(now.timeIntervalSince1970 * 1000)
        var items: [Int64: Appointment] = [:]
        var batch: [[String: Any]] = []
        var result: [Message] = []
        if events.isEmpty {
            result.append(try Message(type: 5, object: ["scheduleTotal": 0, "isLastBatch": true, "eventList": []]))
        }
        let chunkID = Int32.random(in: 1...Int32.max)
        for (index, event) in events.enumerated() {
            guard event.overlaps(window),
                !event.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw WireError.malformed }
            var id: Int64
            repeat { id = .random(in: 1...Int64(Int32.max)) } while existing.contains(id) || items[id] != nil
            items[id] = event
            batch.append([
                "eventType": 0, "eventID": id, "title": event.title, "location": event.location,
                "startTime": Int64(event.start.timeIntervalSince1970),
                "endTime": Int64(event.end.timeIntervalSince1970),
                "createTime": metadataTime, "lastModifiedTime": metadataTime,
                "localTimeOffset": calendar.timeZone.secondsFromGMT(for: event.start),
                "isAllDay": event.allDay,
                "isTomorrowSchedule": event.start > now && !calendar.isDate(event.start, inSameDayAs: now),
                "status": 0, "eventSource": 0,
            ])
            let last = index == events.count - 1
            guard last || batch.count == 30 else { continue }
            var payload: [String: Any] = ["scheduleTotal": events.count, "isLastBatch": last, "eventList": batch]
            if events.count > 30 {
                let number = result.count + 1
                payload["batchNo"] = number
                payload["chunkInfo"] =
                    ["chunkId": chunkID, "batchNo": number, "isLastBatch": last, "currentItems": batch.count]
                    as [String: Any]
            }
            let message = try Message(type: 5, object: payload)
            guard message.encoded.count <= 65531 else { throw WireError.tooLarge }
            result.append(message)
            batch.removeAll(keepingCapacity: true)
        }
        expected = items
        packets = result
    }

    func matches(_ items: [ScheduledItem]) -> Bool {
        guard items.count == expected.count && Set(items.map(\.id)) == ids else { return false }
        return items.allSatisfy { item in
            guard let event = expected[item.id] else { return false }
            if let title = item.title, title != event.title { return false }
            if let location = item.location, location != event.location { return false }
            if let start = item.start,
                Int64(start.timeIntervalSince1970) != Int64(event.start.timeIntervalSince1970)
            {
                return false
            }
            if let end = item.end, Int64(end.timeIntervalSince1970) != Int64(event.end.timeIntervalSince1970) {
                return false
            }
            return item.allDay == nil || item.allDay == event.allDay
        }
    }
}

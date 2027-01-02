import Foundation
import Testing

@testable import ReiNeoKit

struct ScheduleTests {
    @Test func sharedCopiesCanHideTitlesAndLocationsWithoutChangingCalendarEvents() throws {
        let event = appointments(1)[0]
        let hidden = event.forGlasses(titles: false, locations: false)
        #expect(hidden.title == "Busy" && hidden.location.isEmpty)
        #expect(hidden.start == event.start && hidden.end == event.end)
        #expect(event.forGlasses(titles: true, locations: false).title == "First 0")
        #expect(event.location == "Library")
        let share = try ScheduleShare([hidden], excluding: [], now: now, calendar: calendar)
        let text = try #require(share.packets.first?.text)
        #expect(!text.contains("Library") && !text.contains("First"))
        let id = try #require(share.ids.first)
        let unexpected = try ScheduledItem(id: id, fields: ["title": "Busy", "location": "Library"])
        #expect(!share.matches([unexpected]))
    }

    let now = Date(timeIntervalSince1970: 1_730_563_200)
    var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        return cal
    }

    func appointments(_ count: Int) -> [Appointment] {
        (0..<count).map { index in
            let start = calendar.date(byAdding: .day, value: 1, to: now)!.addingTimeInterval(Double(index) * 60)
            return Appointment(
                title: "First \(index)", location: "Library", start: start,
                end: start.addingTimeInterval(600), allDay: false)
        }
    }

    func reply(_ items: [Int64], total: Int? = nil, batch: Int = 1, last: Bool = true) throws -> Message {
        let data: [[String: Any]] = items.enumerated().map {
            [
                "eventID": $0.element, "eventType": 0, "title": "First \($0.offset)", "status": 0,
                "createTime": 1_730_563_200_000, "lastModifiedTime": 1_730_563_200_000,
            ]
        }
        return try Message(
            type: 16,
            object: [
                "dataList": data, "scheduleTotal": total ?? items.count,
                "todoTotal": 0, "batchNo": batch, "isLastBatch": last, "needFullData": true,
            ])
    }

    @Test func calendarWindowIncludesOngoingAndAllDayEventsAcrossTheClockChange() throws {
        let start = calendar.startOfDay(for: now)
        let day = try #require(calendar.date(byAdding: .day, value: 1, to: start))
        let end = try #require(calendar.date(byAdding: .day, value: 2, to: start))
        #expect(end.timeIntervalSince(start) == 49 * 3600)
        let window = try #require(Appointment.interval(from: now, calendar: calendar))
        #expect(window == DateInterval(start: now, end: end))

        let finishing = now.addingTimeInterval(300)
        let ended = Appointment(title: "Past", location: "", start: start, end: now, allDay: false)
        let ongoing = Appointment(title: "Current", location: "", start: start, end: finishing, allDay: false)
        let holiday = Appointment(title: "Holiday", location: "", start: day, end: end, allDay: true)
        let later = Appointment(title: "Later", location: "", start: end, end: end.addingTimeInterval(60), allDay: false)
        let settings = CalendarSyncSettings(calendarIDs: ["work"])
        let snapshot = try CalendarSnapshot(
            [holiday, later, ended, ongoing], settings: settings, interval: window, calendar: calendar)
        #expect(snapshot.events == [ongoing, holiday])
        #expect(snapshot.nextRefresh == finishing)

        let after = try CalendarSnapshot(
            [ongoing, holiday], settings: settings,
            interval: #require(Appointment.interval(from: finishing, calendar: calendar)), calendar: calendar)
        #expect(after.events == [holiday])
        #expect(after.nextRefresh == day)
        let nextDay = try CalendarSnapshot(
            [holiday], settings: settings,
            interval: #require(Appointment.interval(from: day, calendar: calendar)), calendar: calendar)
        #expect(nextDay.nextRefresh == end)
        #expect(after != nextDay)
    }

    @Test func aShortListUsesUnixSecondsForTheEventAndMillisecondsForMetadata() throws {
        let input = appointments(2)
        let share = try ScheduleShare(input, excluding: [1, 2], now: now, calendar: calendar)
        let packet = try #require(share.packets.first)
        #expect(share.packets.count == 1 && packet.type == 5)
        let body = try packet.object()
        #expect(body["batchNo"] == nil && body["chunkInfo"] == nil)
        #expect(body["scheduleTotal"] as? Int == 2 && body.flag("isLastBatch") == true)
        let list = try #require(body["eventList"] as? [[String: Any]])
        let first = try #require(list.first)
        #expect(first["eventType"] as? Int == 0)
        #expect(first["createTime"] as? Int64 == 1_730_563_200_000)
        #expect(first["startTime"] as? Int64 == Int64(input[0].start.timeIntervalSince1970))
        #expect(first["endTime"] as? Int64 == Int64(input[0].end.timeIntervalSince1970))
        #expect(first["localTimeOffset"] as? Int == -18000)
        #expect(first.flag("isTomorrowSchedule") == true)
        #expect(first["location"] as? String == "Library")
        #expect(share.ids.isDisjoint(with: [1, 2]))
        let auth = try ScheduleShare.authorization
        #expect(auth.type == 9)
        #expect(try auth.object()["authStatus"] as? Int == 1)
    }

    @Test func largerSchedulesUseOneChunkIDAndOrderedGroupsOfThirty() throws {
        let share = try ScheduleShare(appointments(61), excluding: [], now: now, calendar: calendar)
        #expect(share.packets.count == 3)
        #expect(share.ids.count == 61)
        var ids = Set<Int>()
        for (i, message) in share.packets.enumerated() {
            let raw = try message.object()
            let chunk = try #require(try raw.nested("chunkInfo"))
            ids.insert(try #require(chunk["chunkId"] as? Int))
            #expect(chunk["batchNo"] as? Int == i + 1 && raw["batchNo"] as? Int == i + 1)
            #expect(chunk["currentItems"] as? Int == (i < 2 ? 30 : 1))
            #expect(chunk.flag("isLastBatch") == (i == 2))
            #expect(raw["scheduleTotal"] as? Int == 61)
        }
        #expect(ids.count == 1)
    }

    @Test func scheduleReaderRequiresACompleteConsistentListAndKeepsMissingTimesUnknown() throws {
        var reader = ScheduleReader()
        #expect(try reader.append(reply([4], total: 2, last: false)) == nil)
        let data = try reader.append(reply([6], total: 2, batch: 2))
        #expect(data?.map(\.id) == [4, 6])
        #expect(data?.first?.start == nil)
        var wrong = ScheduleReader()
        #expect(throws: WireError.malformed) { try wrong.append(ToDoTests().report([2])) }
        #expect(throws: WireError.malformed) { try wrong.append(reply([4, 4])) }
        let response = try wrong.append(reply([]))
        #expect(response == [])
    }

    @Test func anEmptyCalendarClearsTheScheduleWithOneCompleteBatch() throws {
        let share = try ScheduleShare([], excluding: [4], now: now, calendar: calendar)
        let packet = try #require(share.packets.first)
        #expect(share.packets.count == 1 && packet.type == 5)
        let body = try packet.object()
        #expect(body.integer("scheduleTotal") == 0)
        #expect(body.flag("isLastBatch") == true)
        #expect((body["eventList"] as? [[String: Any]])?.isEmpty == true)
        #expect(share.matches([]))
        var reader = ScheduleReader()
        let old = try reader.append(reply([4]))
        #expect(!share.matches(try #require(old)))
    }

    @Test func rejectsAmbiguousEmptiesAndUnknownFutureOrPastEventIntervals() throws {
        let otherType = Message(
            type: 16,
            text:
                #"{"eventType":0,"scheduleTotal":0,"todoTotal":0,"batchNo":1,"isLastBatch":true,"needFullData":true,"dataList":[]}"#
        )
        var todos = ToDoReader()
        #expect(throws: WireError.malformed) { try todos.append(otherType) }
        for delta: Double in [-100, 3 * 86400] {
            let event = Appointment(
                title: "Test", location: "", start: now.addingTimeInterval(delta),
                end: now.addingTimeInterval(delta + 2), allDay: true)
            #expect(throws: WireError.malformed) {
                try ScheduleShare([event], excluding: [], now: now, calendar: calendar)
            }
        }
    }
}

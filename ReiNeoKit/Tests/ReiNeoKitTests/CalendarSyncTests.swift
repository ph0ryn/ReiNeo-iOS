import Foundation
import Synchronization
import Testing

@testable import ReiNeoKit

final class TestCalendars: CalendarSource {
    let access = Mutex(true)
    let events = Mutex<[String: [Appointment]]>(["work": []])
    var authorized: Bool { access.withLock { $0 } }

    func calendars() async throws -> [EventCalendar] {
        guard authorized else { throw CalendarIssue.access }
        return events.withLock { $0.keys.sorted().map { EventCalendar(id: $0, title: $0, account: "Test") } }
    }

    func events(in ids: Set<String>, during interval: DateInterval) async throws -> [Appointment] {
        guard authorized else { throw CalendarIssue.access }
        return try events.withLock { calendars in
            try ids.sorted().flatMap { id in
                guard let events = calendars[id] else { throw CalendarIssue.missing }
                return events.filter { $0.start < interval.end && $0.end > interval.start }
            }
        }
    }
}

extension GlassesRuntime {
    func waitForCalendar() async {
        for await value in updates() where !value.schedule.readingCalendar { return }
    }
}

@Suite(.timeLimit(.minutes(1)))
final class CalendarSyncTests {
    private let suite = "ReiNeoTests.Calendar." + UUID().uuidString
    private let source = TestCalendars()
    private let settings = CalendarSyncSettings(calendarIDs: ["work"])
    private let sample = ScheduleTests()

    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private func glasses(peer: Peer = Peer(id: UUID(), name: "RayNeo")) throws -> ConnectedGlasses {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let runtime = GlassesRuntime(voice: SpeechRuntimeTests().service.client, defaults: defaults, calendarSource: source)
        return ConnectedGlasses(runtime: runtime, peer: peer)
    }

    @Test func emptyCalendarClearsOldEventsButMissingCalendarDoesNot() async throws {
        let g = try glasses()
        try await g.connect()
        await g.runtime.setForeground(true)
        #expect(try await g.messages(on: 22).isEmpty)
        #expect(try await g.runtime.calendarsForSync().map(\.id) == ["work"])
        #expect(try await g.messages(on: 22).isEmpty)

        source.events.withLock { $0.removeAll() }
        await g.runtime.setCalendarSync(settings)
        await g.runtime.waitForCalendar()
        #expect(await g.runtime.state.schedule.calendarIssue == .missing)
        #expect(try await g.messages(on: 22).isEmpty)

        source.events.withLock { $0["work"] = [] }
        await g.runtime.handle(.calendarChanged)
        await g.runtime.waitForCalendar()
        #expect(try await g.messages(on: 22).map(\.type) == [15])
        try await g.receive(22, sample.reply([8]).encoded)
        let frames = try await g.frames(on: 22)
        let batch = try #require(frames.first)
        let message = try Message(decoding: batch.payload)
        #expect(message.type == 5)
        #expect(try message.object().integer("scheduleTotal") == 0)
        let ack = try #require(batch.acknowledgment)
        await g.input(.bytes(.ble, try ack.encode()))
        #expect(try await g.messages(on: 22).map(\.type) == [15])
        try await g.receive(22, sample.reply([]).encoded)
        #expect(try await g.messages(on: 22).map(\.type) == [9])
        #expect(await g.runtime.state.schedule.confirmed == 0)
        #expect(await g.runtime.state.schedule.calendarIssue == nil)
    }

    private func appointment(_ title: String, at start: Date = .now, allDay: Bool = false) -> Appointment {
        Appointment(
            title: title, location: "Library", start: start, end: start.addingTimeInterval(3600), allDay: allDay)
    }

    private func enable(_ g: ConnectedGlasses, _ selection: CalendarSyncSettings) async throws {
        try await g.connect()
        await g.runtime.setForeground(true)
        await g.runtime.setCalendarSync(selection)
        await g.runtime.waitForCalendar()
    }

    private func expectQuery(_ g: ConnectedGlasses, type: Int) async throws {
        let messages = try await g.messages(on: 22)
        #expect(messages.map(\.type) == [15])
        #expect(try messages.first?.object().integer("eventType") == type)
    }

    private func verify(_ batch: Frame, on g: ConnectedGlasses) async throws -> Message {
        let sent = try Message(decoding: batch.payload)
        let list = try #require(try sent.object()["eventList"] as? [[String: Any]])
        let ack = try #require(batch.acknowledgment)
        await g.input(.bytes(.ble, try ack.encode()))
        try await expectQuery(g, type: 0)
        let reply = try Message(
            type: 16, object: [
                "dataList": list, "scheduleTotal": list.count, "todoTotal": 0,
                "batchNo": 1, "isLastBatch": true, "needFullData": true,
            ])
        try await g.receive(22, reply.encoded)
        #expect(try await g.messages(on: 22).map(\.type) == [9])
        #expect(await g.runtime.state.schedule.confirmed == list.count)
        return reply
    }

    @Test func syncsOnlyChosenCalendarsWithoutOpeningTheScheduleAndCoalescesChanges() async throws {
        let g = try glasses()
        let now = Date.now
        let ongoing = appointment("Standup", at: now.addingTimeInterval(-60))
        let tomorrow = try #require(Calendar.current.date(byAdding: .day, value: 1, to: now))
        let allDay = appointment("Holiday", at: Calendar.current.startOfDay(for: tomorrow), allDay: true)
        let personal = appointment("Private")
        source.events.withLock {
            $0["work"] = [ongoing]
            $0["holidays"] = [allDay]
            $0["personal"] = [personal]
        }
        let selection = CalendarSyncSettings(calendarIDs: ["work", "holidays"])
        try await enable(g, selection)
        try await expectQuery(g, type: 1)
        try await g.receive(22, ToDoTests().report([5]).encoded)
        try await expectQuery(g, type: 0)
        try await g.receive(22, sample.reply([]).encoded)
        let frames = try await g.frames(on: 22)
        let batch = try #require(frames.first)
        let message = try Message(decoding: batch.payload)
        let list = try #require(try message.object()["eventList"] as? [[String: Any]])
        #expect(list.compactMap { $0["title"] as? String } == ["Standup", "Holiday"])
        #expect(list.last?.flag("isAllDay") == true && list.last?.flag("isTomorrowSchedule") == true)
        #expect(!message.text.contains("Private") && !message.text.contains("Library"))
        #expect(!message.text.contains("holidays"))
        let reply = try await verify(batch, on: g)

        await g.runtime.setForeground(false)
        source.events.withLock { $0["personal"] = [] }
        await g.runtime.handle(.calendarChanged)
        await g.runtime.waitForCalendar()
        await g.runtime.setForeground(true)
        await g.runtime.waitForCalendar()
        #expect(try await g.frames(on: 22).isEmpty)
        #expect(await g.runtime.state.schedule.confirmed == 2)

        try await g.receive(22, Message(type: 3).encoded)
        await g.runtime.handle(.clockChanged)
        await g.runtime.waitForCalendar()
        try await expectQuery(g, type: 0)
        try await g.receive(22, reply.encoded)
        #expect(try await g.frames(on: 22).isEmpty)
        #expect(await g.runtime.state.schedule.confirmed == 2)

        await g.runtime.setForeground(false)
        source.events.withLock { $0["work"] = [] }
        await g.runtime.handle(.calendarChanged)
        await g.runtime.waitForCalendar()
        try await expectQuery(g, type: 0)
        let changed = appointment("Rescheduled")
        source.events.withLock { $0["work"] = [changed] }
        await g.runtime.handle(.calendarChanged)
        await g.runtime.waitForCalendar()
        #expect(try await g.frames(on: 22).isEmpty)
        try await g.receive(22, reply.encoded)
        let updates = try await g.messages(on: 22)
        #expect(updates.map(\.type) == [5])
        #expect(updates.first?.text.contains("Rescheduled") == true)
        #expect(updates.first?.text.contains("Standup") == false)
    }

    @Test func theLastEventExpiresWithoutAnyUserActionOrCalendarNotification() async throws {
        let g = try glasses()
        try await g.connect()
        await g.runtime.setForeground(true)
        let now = Date.now
        let short = Appointment(
            title: "Ending", location: "", start: now.addingTimeInterval(-60),
            end: now.addingTimeInterval(2), allDay: false)
        source.events.withLock { $0["work"] = [short] }
        await g.runtime.setCalendarSync(settings)
        await g.runtime.waitForCalendar()
        try await expectQuery(g, type: 1)
        try await g.receive(22, ToDoTests().report([]).encoded)
        try await expectQuery(g, type: 0)
        try await g.receive(22, sample.reply([]).encoded)
        let sent = try await g.frames(on: 22)
        let saved = try await verify(#require(sent.first), on: g)

        let requests = try await g.frames(on: 22) { _ in true }
        let query = try Message(decoding: #require(requests.first).payload)
        #expect(query.type == 15 && Date.now >= short.end)
        try await g.receive(22, saved.encoded)
        let frames = try await g.frames(on: 22)
        let clearing = try #require(frames.first)
        #expect(try Message(decoding: clearing.payload).object().integer("scheduleTotal") == 0)
        _ = try await verify(clearing, on: g)
        #expect(await g.runtime.state.schedule.items.isEmpty)
    }

    @Test func consentIsPerPairAndCanBeDisabledOffline() async throws {
        let g = try glasses()
        var selection = settings
        selection.includeTitles = false
        selection.includeLocations = true
        try await enable(g, selection)
        try await expectQuery(g, type: 0)
        await g.runtime.handle(.closed(g.id, "Disconnected"))

        let other = try glasses()
        try await other.connect()
        #expect(await other.runtime.state.schedule.settings == nil)
        #expect(try await other.messages(on: 22).isEmpty)

        let restored = try glasses(peer: g.peer)
        let event = appointment("Hide me")
        source.events.withLock { $0["work"] = [event] }
        try await restored.connect()
        await restored.runtime.waitForCalendar()
        #expect(await restored.runtime.state.schedule.settings == selection)
        try await expectQuery(restored, type: 1)
        try await restored.receive(22, ToDoTests().report([]).encoded)
        try await expectQuery(restored, type: 0)
        try await restored.receive(22, sample.reply([]).encoded)
        let sent = try await restored.messages(on: 22)
        let text = try #require(sent.first?.text)
        #expect(text.contains("Busy") && text.contains("Library") && !text.contains("Hide me"))

        await restored.runtime.handle(.closed(restored.id, "Disconnected"))
        await restored.runtime.setCalendarSync(nil)
        let disabled = try glasses(peer: g.peer)
        try await disabled.connect()
        await disabled.runtime.setForeground(true)
        await disabled.runtime.handle(.calendarChanged)
        await disabled.runtime.waitForCalendar()
        #expect(await disabled.runtime.state.schedule.settings == nil)
        #expect(try await disabled.messages(on: 22).isEmpty)
    }

    @Test func noGrantOrEmptySelectionCannotEnableSync() async throws {
        let g = try glasses()
        try await enable(g, CalendarSyncSettings())
        #expect(await g.runtime.state.schedule.settings == nil)
        #expect(await g.runtime.state.schedule.calendarIssue == .settings)
        source.access.withLock { $0 = false }
        await g.runtime.setCalendarSync(settings)
        #expect(await g.runtime.state.schedule.settings == nil)
        #expect(await g.runtime.state.schedule.calendarIssue == .access)
        #expect(try await g.messages(on: 22).isEmpty)
    }

    @Test func permissionLossDuringPreflightCannotClearAnyEventsAndForegroundResumes() async throws {
        let g = try glasses()
        try await enable(g, settings)
        try await expectQuery(g, type: 0)
        source.access.withLock { $0 = false }
        try await g.receive(22, sample.reply([9]).encoded)
        #expect(try await g.frames(on: 22).isEmpty)
        #expect(await g.runtime.state.schedule.calendarIssue == .access)
        #expect(await g.runtime.state.schedule.items.map(\.id) == [9])
        await g.runtime.setForeground(false)
        source.access.withLock { $0 = true }
        await g.runtime.setForeground(true)
        await g.runtime.waitForCalendar()
        try await expectQuery(g, type: 0)
        #expect(await g.runtime.state.schedule.calendarIssue == nil)
    }

    @Test func turningOffSyncStopsFurtherBatchesAndKeepsTheToDoQueueLive() async throws {
        let g = try glasses()
        let events = (0..<31).map { appointment("Event \($0)") }
        source.events.withLock { $0["work"] = events }
        try await enable(g, settings)
        try await expectQuery(g, type: 1)
        try await g.receive(22, ToDoTests().report([]).encoded)
        try await expectQuery(g, type: 0)
        try await g.receive(22, sample.reply([]).encoded)
        let frames = try await g.frames(on: 22)
        let ack = try #require(frames.first?.acknowledgment)
        await g.runtime.loadToDos()
        await g.runtime.setCalendarSync(nil)
        await g.input(.bytes(.ble, try ack.encode()))
        try await expectQuery(g, type: 0)
        try await g.receive(22, sample.reply([]).encoded)
        try await expectQuery(g, type: 1)
        try await g.receive(22, ToDoTests().report([4]).encoded)
        #expect(await g.runtime.state.toDos.items.map(\.id) == [4])
        #expect(await g.runtime.state.schedule.confirmed == nil)
        #expect(try await g.frames(on: 22).isEmpty)
    }

    @Test func aCalendarUpdateRechecksAChangedDeviceListAndProceedsWhenItSettles() async throws {
        let g = try glasses()
        let event = appointment("Morning")
        source.events.withLock { $0["work"] = [event] }
        try await enable(g, settings)
        try await expectQuery(g, type: 1)
        try await g.receive(22, ToDoTests().report([]).encoded)
        try await expectQuery(g, type: 0)
        try await g.receive(22, sample.reply([]).encoded)
        let sent = try await g.frames(on: 22)
        _ = try await verify(#require(sent.first), on: g)

        let next = appointment("Afternoon")
        source.events.withLock { $0["work"] = [next] }
        await g.runtime.handle(.calendarChanged)
        await g.runtime.waitForCalendar()
        try await expectQuery(g, type: 0)
        try await g.receive(22, sample.reply([]).encoded)
        try await expectQuery(g, type: 0)
        try await g.receive(22, sample.reply([]).encoded)
        let updates = try await g.messages(on: 22)
        #expect(updates.map(\.type) == [5])
        #expect(updates.first?.text.contains("Afternoon") == true)
    }
}

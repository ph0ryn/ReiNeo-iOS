import Foundation
import Testing

@testable import ReiNeoKit

struct ScheduleRuntimeTests {
    let g = ConnectedGlasses()
    let sample = ScheduleTests()

    func connect() async throws {
        try await g.connect()
        await g.runtime.setForeground(true)
        _ = try await g.messages(on: 22)
    }

    func requestTypes() async throws -> [Int] {
        try await g.messages(on: 22).compactMap { try $0.object().integer("eventType") }
    }

    func open(_ ids: [Int64] = []) async throws -> [ScheduledItem] {
        try await connect()
        await g.runtime.loadSchedule()
        #expect(try await requestTypes() == [0])
        try await g.receive(22, sample.reply(ids).encoded)
        let state = await g.runtime.state.schedule
        #expect(state.loaded)
        return state.items
    }

    func events(_ count: Int) -> [Appointment] {
        let start = Date.now.addingTimeInterval(60)
        return (0..<count).map {
            Appointment(
                title: "First \($0)", location: "", start: start, end: start.addingTimeInterval(300), allDay: false)
        }
    }

    @Test func onlyOneEventQueryRunsAtATimeEvenWhenBothEmptyRepliesHaveNoType() async throws {
        try await connect()
        await g.runtime.loadToDos()
        await g.runtime.loadSchedule()
        #expect(try await requestTypes() == [1])
        try await g.receive(22, ToDoTests().report([]).encoded)
        #expect(try await requestTypes() == [0])
        #expect(await !g.runtime.state.schedule.loaded)
        try await g.receive(22, sample.reply([]).encoded)
        #expect(await g.runtime.state.schedule.loaded)
        await g.runtime.loadSchedule()
        await g.runtime.loadToDos()
        #expect(try await requestTypes() == [0])
        try await g.receive(22, sample.reply([2]).encoded)
        #expect(try await requestTypes() == [1])
        try await g.receive(22, ToDoTests().report([3]).encoded)
        #expect(await g.runtime.state.toDos.items.map(\.id) == [3])
        #expect(await g.runtime.state.schedule.items.map(\.id) == [2])
    }

    @Test func readsBeforeReplacingAndVerifiesEveryBatchBeforeAuthorizingTheWidget() async throws {
        let old = try await open([16])
        await g.runtime.replaceSchedule(events(31), replacing: old)
        #expect(try await requestTypes() == [0])
        try await g.receive(22, sample.reply([16]).encoded)
        var ids: [Int64] = []
        for _ in 0..<2 {
            let sent = try await g.frames(on: 22)
            #expect(sent.count == 1)
            let frame = try #require(sent.first)
            let packet = try Message(decoding: frame.payload)
            #expect(packet.type == 5)
            let values = try packet.object()
            ids += try #require(values["eventList"] as? [[String: Any]]).compactMap { $0["eventID"] as? Int64 }
            try await g.receive(22, Message(type: 14, text: #"{"sourceType":5,"successCount":1}"#).encoded)
            #expect(try await g.frames(on: 22).isEmpty)
            let ack = try #require(frame.acknowledgment)
            await g.runtime.handle(.input(g.id, .bytes(.ble, try ack.encode())))
        }
        #expect(ids.count == 31)
        #expect(try await g.messages(on: 22).map(\.type) == [15])
        #expect(await g.runtime.state.schedule.confirmed == nil)
        try await g.receive(22, sample.reply(ids).encoded)
        #expect(try await g.messages(on: 22).map(\.type) == [9])
        #expect(await g.runtime.state.schedule.confirmed == 31)
        #expect(await g.runtime.state.schedule.issue == nil)
    }

    @Test func staleOrAmbiguousSnapshotsNeverStartAReplacement() async throws {
        let old = try await open([6])
        await g.runtime.replaceSchedule(events(1), replacing: old)
        try await g.receive(22, sample.reply([7]).encoded)
        #expect(try await g.messages(on: 22).map(\.type) == [15])
        #expect(await g.runtime.state.schedule.issue != nil)
        await g.runtime.loadToDos()
        try await g.receive(22, sample.reply([5]).encoded)
        #expect(await !g.runtime.state.toDos.loaded)
        await g.runtime.loadSchedule()
        try await g.receive(22, sample.reply([]).encoded)
        #expect(await !g.runtime.state.schedule.loaded)
        _ = try await g.messages(on: 22)
        await g.runtime.replaceSchedule(events(1), replacing: [])
        #expect(try await g.messages(on: 22).isEmpty)
    }

    @Test func noImplicitSendOrRetryAfterBackgroundCancellationOrDisconnect() async throws {
        let old = try await open()
        await g.runtime.setForeground(false)
        await g.runtime.replaceSchedule(events(1), replacing: old)
        #expect(try await g.messages(on: 22).isEmpty)
        await g.runtime.setForeground(true)
        await g.runtime.replaceSchedule(events(1), replacing: old)
        try await g.receive(22, sample.reply([]).encoded)
        #expect(try await g.messages(on: 22).map(\.type) == [15, 5])
        await g.runtime.handle(.closed(g.id, "Disconnected"))
        #expect(await !g.runtime.state.schedule.busy)
        #expect(await !g.runtime.state.schedule.loaded)
        #expect(await g.runtime.state.schedule.items.isEmpty)
        #expect(try await g.messages(on: 22).isEmpty)
    }

    @Test func sameCountWithDifferentEventIdsIsNotAConfirmedWrite() async throws {
        let old = try await open()
        await g.runtime.replaceSchedule(events(1), replacing: old)
        try await g.receive(22, sample.reply([]).encoded)
        let frames = try await g.frames(on: 22)
        let ack = try #require(frames.last?.acknowledgment)
        await g.runtime.handle(.input(g.id, .bytes(.ble, try ack.encode())))
        try await g.receive(22, sample.reply([-1]).encoded)
        #expect(try await g.messages(on: 22).map(\.type) == [15])
        #expect(await g.runtime.state.schedule.issue != nil)
        #expect(await g.runtime.state.schedule.confirmed == nil)
    }

    @Test func explicitRejectionOfAnEventStopsPendingBatchesAndReadsTheActualList() async throws {
        let original = try await open()
        await g.runtime.replaceSchedule(events(31), replacing: original)
        try await g.receive(22, sample.reply([]).encoded)
        let frames = try await g.frames(on: 22)
        let batch = try #require(frames.last)
        let values = try Message(decoding: batch.payload).object()
        let first = try #require((values["eventList"] as? [[String: Any]])?.first)
        let id = try #require(first["eventID"] as? Int64)
        let fail = try Message(
            type: 14,
            object: [
                "sourceType": 5, "successCount": 0,
                "failList": [["eventID": id, "errorCode": 1]],
            ])
        try await g.receive(22, fail.encoded)
        let ack = try #require(batch.acknowledgment)
        await g.runtime.handle(.input(g.id, .bytes(.ble, try ack.encode())))
        #expect(try await g.messages(on: 22).map(\.type) == [15])
        try await g.receive(22, sample.reply([]).encoded)
        #expect(await g.runtime.state.schedule.issue != nil)
        #expect(await !g.runtime.state.schedule.busy)
    }

    @Test func hiddenListsCoalesceInvalidationsUntilOpened() async throws {
        _ = try await open([1])
        await g.runtime.loadToDos()
        try await g.receive(22, ToDoTests().report([2]).encoded)
        _ = try await requestTypes()
        for type: UInt32 in [3, 4, 10, 10] {
            try await g.receive(22, Message(type: type, text: "{}").encoded)
        }
        #expect(try await requestTypes().isEmpty)
        #expect(await !g.runtime.state.schedule.busy)
        #expect(await !g.runtime.state.toDos.busy)
        await g.runtime.showSchedule(true)
        #expect(try await requestTypes() == [0])
        try await g.receive(22, sample.reply([3]).encoded)
        try await g.receive(22, Message(type: 10).encoded)
        #expect(try await requestTypes() == [0])
        try await g.receive(22, sample.reply([4]).encoded)
        await g.runtime.showSchedule(false)
        await g.runtime.showSchedule(true)
        #expect(try await requestTypes() == [0])
        try await g.receive(22, sample.reply([4]).encoded)
        await g.runtime.showSchedule(false)
        await g.runtime.showToDos(true)
        #expect(try await requestTypes() == [1])
        try await g.receive(22, ToDoTests().report([5]).encoded)
        try await g.receive(22, Message(type: 10).encoded)
        #expect(try await requestTypes() == [1])
    }

    @Test func replacingScheduleReadsStaleToDoIDsBeforeCheckingForConflicts() async throws {
        let old = try await open([1])
        try await g.receive(22, Message(type: 10).encoded)
        await g.runtime.replaceSchedule(events(1), replacing: old)
        #expect(try await requestTypes() == [1])
        try await g.receive(22, ToDoTests().report([2]).encoded)
        #expect(try await requestTypes() == [0])
        try await g.receive(22, sample.reply([3]).encoded)
        #expect(try await requestTypes().isEmpty)
        #expect(await g.runtime.state.schedule.issue != nil)
        #expect(await !g.runtime.state.schedule.busy)
    }

    @Test func addingAToDoChecksStaleScheduleIDsAndRejectsAnInterruptedRead() async throws {
        _ = try await open([1])
        await g.runtime.loadToDos()
        try await g.receive(22, ToDoTests().report([2]).encoded)
        _ = try await requestTypes()
        try await g.receive(22, Message(type: 10).encoded)
        let result = Task { await g.runtime.saveToDo(ToDoDraft(), title: "New", important: false) }
        let limit = ContinuousClock.now.advanced(by: .seconds(1))
        while await !g.runtime.state.schedule.busy && ContinuousClock.now < limit { await Task.yield() }
        #expect(try await requestTypes() == [0])
        try await g.receive(22, sample.reply([4]).encoded)
        #expect(try await requestTypes() == [1])
        await g.runtime.expireToDos()
        if case .confirmed = await result.value { Issue.record("A failed preflight cannot confirm an edit") }
        #expect(try await requestTypes().isEmpty)
    }

    @Test func replacingScheduleContinuesWhenBackgroundedDuringStaleToDoCheck() async throws {
        let old = try await open([1])
        try await g.receive(22, Message(type: 4).encoded)
        await g.runtime.replaceSchedule(events(1), replacing: old)
        #expect(try await requestTypes() == [1])
        await g.runtime.setForeground(false)
        try await g.receive(22, ToDoTests().report([2]).encoded)
        #expect(try await requestTypes() == [0])
        try await g.receive(22, sample.reply([3]).encoded)
        #expect(await g.runtime.state.schedule.issue != nil)
        #expect(await !g.runtime.state.schedule.busy)
    }

    @Test func backgroundedListsDeferNotificationsUntilForegroundAndClearHiddenToDoCount() async throws {
        try await connect()
        await g.runtime.showToDos(true)
        #expect(try await requestTypes() == [1])
        try await g.receive(22, ToDoTests().report([5]).encoded)
        #expect(await g.runtime.state.toDos.loaded)

        await g.runtime.showToDos(false)
        try await g.receive(22, Message(type: 4).encoded)
        #expect(try await requestTypes().isEmpty)
        #expect(await g.runtime.state.toDos.stale)

        await g.runtime.showToDos(true)
        #expect(try await requestTypes() == [1])
        try await g.receive(22, ToDoTests().report([5]).encoded)
        #expect(await !g.runtime.state.toDos.stale)
        await g.runtime.setForeground(false)
        try await g.receive(22, Message(type: 4).encoded)
        #expect(try await requestTypes().isEmpty)
        #expect(await g.runtime.state.toDos.stale)

        await g.runtime.setForeground(true)
        #expect(try await requestTypes() == [1])
    }
}

import Foundation
import Testing

@testable import ReiNeoKit

struct ToDoTests {
    @Test func anUnspecifiedSourceStaysUnspecifiedOnEdit() throws {
        let full = try report([1])
        let incoming = Message(type: 16, text: full.text.replacingOccurrences(of: #""eventSource":2,"#, with: ""))
        var reader = ToDoReader()
        let list = try reader.append(incoming)
        let item = try #require(list?.first)
        let updated = try item.updating(title: "Edited", important: true, completed: false)
        #expect(try Message(decoding: updated.save()).object()["eventSource"] == nil)
    }

    func report(_ ids: [Int], batch: Int = 1, last: Bool = true, total: Int? = nil) throws -> Message {
        let items: [[String: Any]] = ids.map { id in
            [
                "eventID": id, "eventType": 1, "createTime": 1_730_000_000_000,
                "lastModifiedTime": 1_730_000_000_001,
                "title": "Task \(id)", "isImportant": id == 2, "eventSource": 2, "status": id == 1 ? 1 : 0,
            ]
        }
        return try Message(
            type: 16,
            object: [
                "scheduleTotal": 0, "todoTotal": total ?? items.count,
                "batchNo": batch, "isLastBatch": last, "needFullData": true, "chunkInfo": [String: String](),
                "dataList": items,
            ])
    }

    @Test func onlyTheLastCompleteBatchCanReplaceTheList() throws {
        var reader = ToDoReader()
        #expect(try reader.append(report([1], last: false, total: 2)) == nil)
        let response = try reader.append(report([2], batch: 2, total: 2))
        let list = try #require(response)
        #expect(list.map(\.id) == [1, 2])
        #expect(list[0].completed)
        #expect(list[1].important)
        #expect(list[1].source == 2)
        let edit = try list[1].updating(title: "  Today ", important: false, completed: true)
        let message = try Message(decoding: edit.save())
        #expect(message.type == 2)
        let body = try message.object()
        #expect(body["title"] as? String == "Today")
        #expect(body["createTime"] as? Int64 == 1_730_000_000_000)
        #expect(body["status"] as? Int == 1)
        #expect(body["eventSource"] as? Int == 2)
        var missing = ToDoReader()
        #expect(throws: WireError.self) { try missing.append(report([1], batch: 2)) }
        #expect(throws: WireError.self) { try missing.append(report([1, 1])) }
        #expect(throws: WireError.self) { try missing.append(report([1], total: 3)) }
        var empty = ToDoReader()
        #expect(try empty.append(report([])) == [])
    }

    @Test func aToDoChangedOnTheGlassesWhileSelectingCannotBeDeleted() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.loadToDos()
        try await g.receive(22, report([1, 2, 3]).encoded)
        _ = try await g.messages(on: 22)
        let selected = await g.runtime.state.toDos.items.filter { $0.id <= 2 }
        await g.runtime.deleteToDos(selected)
        #expect(try await g.messages(on: 22).map(\.type) == [15])
        let updated = try report([1, 2, 3]).text.replacingOccurrences(of: "Task 1", with: "Keep this")
        try await g.receive(22, Message(type: 16, text: updated).encoded)
        #expect(try await g.messages(on: 22).isEmpty)
        #expect(await g.runtime.state.toDos.items.first?.title == "Keep this")
        #expect(await g.runtime.state.toDos.deletion == nil)
        #expect(await g.runtime.state.issue != nil)
    }

    @Test func deletingTheLastToDoRequestsOneDeletionAndConfirmsAnEmptyList() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.loadToDos()
        try await g.receive(22, report([2]).encoded)
        await g.runtime.deleteToDos(g.runtime.state.toDos.items)
        #expect(try await g.messages(on: 22).map(\.type) == [15, 15])
        try await g.receive(22, report([2]).encoded)
        let sent = try await g.messages(on: 22)
        try #require(sent.map(\.type) == [7, 15])
        let deletion = try sent[0].object()
        #expect(deletion.integer("eventType") == 1)
        #expect(deletion.integer("todoTotal") == 1)
        #expect(deletion["eventIDList"] as? [Int] == [2])
        try await g.receive(22, report([]).encoded)
        let list = await g.runtime.state.toDos
        #expect(list.loaded && !list.busy)
        #expect(list.items.isEmpty)
        #expect(list.deletion == .init(deleted: 1, remaining: [], unconfirmed: []))
    }

    @Test func deletingMultipleItemsSeparatesRemainingFromUnconfirmed() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.loadToDos()
        try await glasses.receive(22, report([1, 2, 3]).encoded)
        #expect(await runtime.state.toDos.items.count == 3)
        let first = await runtime.state.toDos.items.filter { $0.id <= 2 }
        await runtime.deleteToDos(first)
        try await glasses.receive(22, report([1, 2, 3]).encoded)
        #expect(await runtime.state.toDos.busy)
        let sent = try await glasses.messages(on: 22)
        let deletion = try #require(sent.first { $0.type == 7 }).object()
        #expect(deletion.integer("todoTotal") == 2)
        #expect(deletion["eventIDList"] as? [Int] == [1, 2])
        try await glasses.receive(22, Message(type: 14, text: #"{"sourceType":7,"successCount":2}"#).encoded)
        #expect(await runtime.state.toDos.items.count == 3)
        try await glasses.receive(22, report([1, 3]).encoded)
        #expect(await runtime.state.toDos.deletion == .init(deleted: 1, remaining: [1], unconfirmed: []))
        await runtime.deleteToDos(runtime.state.toDos.items)
        try await glasses.receive(22, report([1, 3]).encoded)
        await runtime.handle(.closed(glasses.id, "Disconnected"))
        #expect(await runtime.state.toDos.deletion == .init(deleted: 0, remaining: [], unconfirmed: [1, 3]))
        #expect(await !runtime.state.toDos.busy)
        #expect(await !runtime.state.toDos.loaded)
        let next = ConnectedGlasses(runtime: runtime, peer: glasses.peer)
        await runtime.handle(.opened(next.id, next.peer))
        try await next.authenticate()
        await runtime.loadToDos()
        #expect(await runtime.state.toDos.deletion?.unconfirmed == [1, 3])
        try await next.receive(22, report([3]).encoded)
        #expect(await runtime.state.toDos.deletion == .init(deleted: 1, remaining: [3], unconfirmed: []))
        #expect(try await next.messages(on: 22).map(\.type) == [15])
    }

    @Test func recheckingADeletionAccountsForUnrelatedNewItemsAndDoesNotResendTheWrite() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.loadToDos()
        try await g.receive(22, report([1, 2]).encoded)
        _ = try await g.messages(on: 22)
        let first = try #require(await g.runtime.state.toDos.items.first)
        await g.runtime.deleteToDos([first])
        #expect(try await g.messages(on: 22).map(\.type) == [15])
        try await g.receive(22, report([2, 3, 1]).encoded)
        let write = try await g.messages(on: 22)
        #expect(write.map(\.type) == [7, 15])
        #expect(try write.first?.object().integer("todoTotal") == 1)
        #expect(try write.first?.object()["eventIDList"] as? [Int] == [1])
        try await g.receive(22, report([2, 3]).encoded)
        #expect(await g.runtime.state.toDos.deletion == .init(deleted: 1, remaining: [], unconfirmed: []))
    }

    @Test func losingTheLinkBeforeTheCheckDoesNotClaimThatADeletionWasSent() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.loadToDos()
        try await g.receive(22, report([1]).encoded)
        await g.runtime.deleteToDos(g.runtime.state.toDos.items)
        await g.runtime.handle(.closed(g.id, "Out of range"))
        #expect(await g.runtime.state.toDos.deletion == nil)
        #expect(try await g.messages(on: 22).map(\.type) == [15, 15])
    }

    private func waitForRead(_ g: ConnectedGlasses) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await !g.runtime.state.toDos.busy, ContinuousClock.now < deadline { await Task.yield() }
        try #require(try await g.messages(on: 22).map(\.type) == [15])
    }

    private func listWith(_ write: Message) throws -> Message {
        var result = try report([1]).object()
        result["dataList"] = [try write.object()]
        return try Message(type: 16, object: result)
    }

    private func submitNewToDo(_ g: ConnectedGlasses) async throws -> (Task<ToDoSaveResult, Never>, Message) {
        try await g.connect()
        await g.runtime.loadToDos()
        try await g.receive(22, report([]).encoded)
        _ = try await g.messages(on: 22)
        let initial = Task { await g.runtime.saveToDo(ToDoDraft(), title: "Call", important: true) }
        try await waitForRead(g)
        try await g.receive(22, report([]).encoded)
        let sent = try await g.messages(on: 22)
        try #require(sent.map(\.type) == [2, 15])
        return (initial, sent[0])
    }

    @Test func retryingANewToDoAfterLostVerificationDoesNotAddAnotherItem() async throws {
        let g = ConnectedGlasses()
        let (initial, write) = try await submitNewToDo(g)
        let saved = try listWith(write)
        await g.runtime.handle(.closed(g.id, "Disconnected before verification"))
        guard case .unconfirmed(let draft, _) = await initial.value else {
            Issue.record("A write without a matching list cannot be confirmed")
            return
        }

        let next = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        await next.runtime.handle(.opened(next.id, next.peer))
        try await next.authenticate()
        await next.runtime.loadToDos()
        try await next.receive(22, saved.encoded)
        #expect(try await next.messages(on: 22).map(\.type) == [15])
        let retry = Task { await next.runtime.saveToDo(draft, title: "Call", important: true) }
        try await waitForRead(next)
        try await next.receive(22, saved.encoded)
        #expect(try await next.messages(on: 22).isEmpty)
        guard case .confirmed = await retry.value else {
            Issue.record("The newly read list confirms the previous write")
            return
        }
        #expect(await next.runtime.state.toDos.items.count == 1)
    }

    enum Retry: CaseIterable { case missing, editedDraft, changedOnGlasses, newDraft, otherGlasses }

    @Test(arguments: Retry.allCases)
    func aTimedOutWriteBelongsOnlyToItsOwnDraftAndGlasses(_ retry: Retry) async throws {
        let g = ConnectedGlasses()
        let (initial, write) = try await submitNewToDo(g)
        let originalID = try #require(try write.object().integer("eventID"))
        await g.runtime.expireToDos()
        guard case .unconfirmed(let draft, _) = await initial.value else {
            Issue.record("A timeout cannot confirm a write")
            return
        }
        let target = retry == .otherGlasses ? ConnectedGlasses() : g
        if retry == .otherGlasses { try await target.connect() }
        await target.runtime.loadToDos()
        var list = try listWith(write)
        if retry == .missing {
            var empty = try report([]).object()
            empty["eventType"] = 1
            list = try Message(type: 16, object: empty)
        }
        try await target.receive(22, list.encoded)
        #expect(try await target.messages(on: 22).map(\.type) == [15])
        let title = retry == .editedDraft ? "Call tomorrow" : "Call"
        let result = Task {
            await target.runtime.saveToDo(retry == .newDraft ? ToDoDraft() : draft, title: title, important: true)
        }
        if retry == .otherGlasses {
            if case .confirmed = await result.value { Issue.record("Confirmed on unrelated glasses") }
            #expect(try await target.messages(on: 22).isEmpty)
            return
        }

        try await waitForRead(target)
        if retry == .changedOnGlasses {
            let changed = Message(type: 16, text: list.text.replacingOccurrences(of: "Call", with: "Text instead"))
            try await target.receive(22, changed.encoded)
            if case .confirmed = await result.value { Issue.record("Confirmed a conflicting device edit") }
            #expect(try await target.messages(on: 22).isEmpty)
            #expect(await target.runtime.state.toDos.items.first?.title == "Text instead")
            return
        }
        try await target.receive(22, list.encoded)
        let resent = try await target.messages(on: 22)
        try #require(resent.map(\.type) == [2, 15])
        let next = try resent[0].object()
        let newID = try #require(next.integer("eventID"))
        #expect((newID == originalID) == (retry != .newDraft))
        #expect(next["title"] as? String == title)
        var confirmed = try listWith(resent[0])
        if retry == .newDraft {
            var fields = try report([1, 2]).object()
            fields["dataList"] = [try write.object(), next]
            confirmed = try Message(type: 16, object: fields)
        }
        try await target.receive(22, confirmed.encoded)
        if case .unconfirmed = await result.value { Issue.record("Missed a matching readback") }
        #expect(await target.runtime.state.toDos.items.count == (retry == .newDraft ? 2 : 1))
    }

    @Test func retryingAnEditAfterTwoLostRepliesKeepsTheLastConfirmedVersion() async throws {
        let g = ConnectedGlasses()
        let (initial, write) = try await submitNewToDo(g)
        let confirmed = try listWith(write)
        let originalID = try #require(try write.object().integer("eventID"))
        var pending = initial
        for _ in 0..<2 {
            await g.runtime.expireToDos()
            guard case .unconfirmed(let draft, _) = await pending.value else {
                Issue.record("A timeout cannot confirm a write")
                return
            }
            await g.runtime.loadToDos()
            try await g.receive(22, confirmed.encoded)
            _ = try await g.messages(on: 22)
            pending = Task { await g.runtime.saveToDo(draft, title: "Call tomorrow", important: true) }
            try await waitForRead(g)
            try await g.receive(22, confirmed.encoded)
            let packets = try await g.messages(on: 22)
            try #require(packets.map(\.type) == [2, 15])
            #expect(try packets[0].object().integer("eventID") == originalID)
            #expect(try packets[0].object()["title"] as? String == "Call tomorrow")
        }
        let updated = Message(type: 16, text: confirmed.text.replacingOccurrences(of: "Call", with: "Call tomorrow"))
        try await g.receive(22, updated.encoded)
        if case .unconfirmed = await pending.value { Issue.record("Missed a matching readback") }
    }

    @Test func aFailedPreflightDoesNotReserveASubmittedItem() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.loadToDos()
        try await g.receive(22, report([]).encoded)
        _ = try await g.messages(on: 22)
        let initial = Task { await g.runtime.saveToDo(ToDoDraft(), title: "Call", important: true) }
        try await waitForRead(g)
        await g.runtime.expireToDos()
        guard case .unconfirmed(let draft, _) = await initial.value else {
            Issue.record("No item has been sent")
            return
        }
        #expect(draft.sent == nil)
        #expect(try await g.messages(on: 22).isEmpty)
    }

    @Test(arguments: [false, true])
    func anEditorCanDismissOnlyAfterTheGlassesReturnTheSavedFields(conflict: Bool) async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.loadToDos()
        try await g.receive(22, report([1, 2]).encoded)
        let item = try #require(await g.runtime.state.toDos.items.first)
        _ = try await g.messages(on: 22)
        let result = Task {
            await g.runtime.saveToDo(ToDoDraft(item: item), title: "Updated title", important: true)
        }
        try await waitForRead(g)
        if conflict {
            try await g.receive(22, report([2]).encoded)
            #expect(try await g.messages(on: 22).isEmpty)
            if case .confirmed = await result.value { Issue.record("Confirmed a conflicting device edit") }
        } else {
            try await g.receive(22, report([1, 2]).encoded)
            let packets = try await g.messages(on: 22)
            #expect(packets.map(\.type) == [2, 15])
            let saved = try #require(packets.first).object()
            var reply = try report([1, 2]).object()
            var list = try #require(reply["dataList"] as? [[String: Any]])
            list[0] = saved
            reply["dataList"] = list
            try await g.receive(22, Message(type: 16, object: reply).encoded)
            if case .unconfirmed = await result.value { Issue.record("Missed a matching readback") }
            #expect(await g.runtime.state.toDos.items.first?.title == "Updated title")
        }
    }

    @Test func anUnchangedEditOnlyReadsOnce() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.loadToDos()
        try await g.receive(22, report([1]).encoded)
        _ = try await g.messages(on: 22)
        let item = try #require(await g.runtime.state.toDos.items.first)
        let result = Task {
            await g.runtime.saveToDo(ToDoDraft(item: item), title: "  Task 1 ", important: false, completed: true)
        }
        try await waitForRead(g)
        try await g.receive(22, report([1]).encoded)
        #expect(try await g.messages(on: 22).isEmpty)
        #expect(await !g.runtime.state.toDos.busy)
        if case .unconfirmed = await result.value { Issue.record("Expected confirmation from preflight") }
    }
}

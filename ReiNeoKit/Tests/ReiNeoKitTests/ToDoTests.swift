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
        #expect(try updated.save().object()["eventSource"] == nil)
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
        let message = try edit.save()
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
        #expect(try write.first?.object().integer("todoTotal") == 2)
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

    @Test(arguments: [false, true])
    func anEditorCanDismissOnlyAfterTheGlassesReturnTheSavedFields(conflict: Bool) async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.loadToDos()
        try await g.receive(22, report([1, 2]).encoded)
        let item = try #require(await g.runtime.state.toDos.items.first)
        _ = try await g.messages(on: 22)
        let result = Task {
            await g.runtime.saveToDo(replacing: item, title: "Updated title", important: true, completed: false)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await !g.runtime.state.toDos.busy, ContinuousClock.now < deadline { await Task.yield() }
        #expect(try await g.messages(on: 22).map(\.type) == [15])
        if conflict {
            try await g.receive(22, report([2]).encoded)
            #expect(try await g.messages(on: 22).isEmpty)
            #expect(await !result.value)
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
            #expect(await result.value)
            #expect(await g.runtime.state.toDos.items.first?.title == "Updated title")
        }
    }
}

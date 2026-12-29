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

    @Test func deletingMultipleItemsSeparatesRemainingFromUnconfirmed() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.loadToDos()
        try await glasses.receive(22, report([1, 2, 3]).encoded)
        #expect(await runtime.state.toDos.items.count == 3)
        await runtime.deleteToDos([1, 2])
        #expect(await runtime.state.toDos.busy)
        try await glasses.receive(22, Message(type: 14, text: #"{"sourceType":7,"successCount":2}"#).encoded)
        #expect(await runtime.state.toDos.items.count == 3)
        try await glasses.receive(22, report([1, 3]).encoded)
        #expect(await runtime.state.toDos.deletion == .init(deleted: 1, remaining: [1], unconfirmed: []))
        await runtime.deleteToDos([1, 3])
        await runtime.handle(.closed(glasses.id, "Disconnected"))
        #expect(await runtime.state.toDos.deletion == .init(deleted: 0, remaining: [], unconfirmed: [1, 3]))
        #expect(await !runtime.state.toDos.busy)
        #expect(await !runtime.state.toDos.loaded)
    }
}

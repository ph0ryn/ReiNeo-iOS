import Foundation

public struct ToDo: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let title: String
    public let important: Bool
    public let completed: Bool
    let created: Int64
    let modified: Int64
    let source: Int?

    private static var now: Int64 { Int64(Date.now.timeIntervalSince1970 * 1000) }

    static func make(title: String, important: Bool, excluding: Set<Int64>) throws -> Self {
        var id: Int64
        repeat { id = .random(in: 1...Int64(Int32.max)) } while excluding.contains(id)
        let now = Self.now
        return try Self(
            id: id, title: title, important: important, completed: false, created: now, modified: now, source: 0
        )
        .updating(title: title, important: important, completed: false)
    }

    func updating(title: String, important: Bool, completed: Bool) throws -> Self {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw WireError.malformed }
        return Self(
            id: id, title: clean, important: important, completed: completed,
            created: created, modified: Self.now, source: source)
    }

    func save() throws -> Message {
        var fields: [String: Any] = [
            "eventType": 1, "eventID": id, "title": title, "isImportant": important,
            "status": completed ? 1 : 0,
            "createTime": created, "lastModifiedTime": modified,
        ]
        fields["eventSource"] = source
        let message = try Message(type: 2, object: fields)
        guard message.encoded.count <= 65531 else { throw WireError.tooLarge }
        return message
    }
}

struct ToDoReader {
    private var next = 1
    private var total: Int?
    private var items: [ToDo] = []

    static let query = Message(
        type: 15, text: #"{"queryType":0,"eventType":1,"lastSyncTime":0,"eventIDList":[],"needFullData":true}"#)

    mutating func append(_ message: Message) throws -> [ToDo]? {
        let body = try message.object()
        guard message.type == 16, let batch = body["batchNo"] as? Int, batch == next,
            let count = body["todoTotal"] as? Int, count >= 0, total == nil || total == count,
            let last = body.flag("isLastBatch"), body.flag("needFullData") == true,
            let data = body["dataList"] as? [[String: Any]], items.count + data.count <= count
        else { throw WireError.malformed }
        var seen = Set(items.map(\.id))
        let additions = try data.map { item in
            guard item["eventType"] as? Int == 1, let id = item["eventID"] as? Int64, seen.insert(id).inserted,
                let title = item["title"] as? String, let created = item["createTime"] as? Int64,
                let modified = item["lastModifiedTime"] as? Int64,
                let important = item.flag("isImportant"), let completed = item.flag("status")
            else {
                throw WireError.malformed
            }
            return ToDo(
                id: id, title: title, important: important, completed: completed, created: created,
                modified: modified, source: item["eventSource"] as? Int)
        }
        guard !last || items.count + additions.count == count else { throw WireError.malformed }
        items.append(contentsOf: additions)
        total = count
        next += 1
        return last ? items : nil
    }
}

public struct ToDoList: Sendable, Equatable {
    public struct Deletion: Sendable, Equatable {
        public let deleted: Int
        public let remaining: Set<Int64>
        public let unconfirmed: Set<Int64>
    }
    public internal(set) var items: [ToDo] = []
    public internal(set) var loaded = false
    public internal(set) var busy = false
    public internal(set) var deletion: Deletion?
}

struct ToDoSync {
    enum Operation {
        case read
        case save(ToDo)
        case delete(Set<Int64>)
    }
    let operation: Operation
    var reader = ToDoReader()
    var deadline: Task<Void, Never>?
}

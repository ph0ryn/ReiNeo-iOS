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

    func matchesSavedFields(_ other: Self) -> Bool {
        id == other.id && title == other.title && important == other.important && completed == other.completed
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

typealias ToDoReader = GlassesEventReader<ToDo>

extension ToDo: GlassesEvent {
    static let eventType = 1

    init(id: Int64, fields: [String: Any]) throws {
        guard let title = fields["title"] as? String, let created = fields["createTime"] as? Int64,
            let modified = fields["lastModifiedTime"] as? Int64,
            let important = fields.flag("isImportant"), let completed = fields.flag("status")
        else { throw WireError.malformed }
        self.init(
            id: id, title: title, important: important, completed: completed, created: created,
            modified: modified, source: fields.integer("eventSource"))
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
        case checkEdit(ToDo, original: ToDo?)
        case checkDeletion([ToDo])
        case save(ToDo)
        case verifyDeletion(Set<Int64>)
    }
    let operation: Operation
    var reader = ToDoReader()
    var deadline: Task<Void, Never>?
}

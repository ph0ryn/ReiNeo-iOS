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

    func save() throws -> Data {
        var fields: [String: Any] = [
            "eventType": 1, "eventID": id, "title": title, "isImportant": important,
            "status": completed ? 1 : 0,
            "createTime": created, "lastModifiedTime": modified,
        ]
        fields["eventSource"] = source
        let bytes = try Message(type: 2, object: fields).encoded
        guard bytes.count <= 65531 else { throw WireError.tooLarge }
        return bytes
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
    public internal(set) var stale = false
    public internal(set) var busy = false
    public internal(set) var deletion: Deletion?
}

/// Each editor keeps its own attempt across a failed confirmation or reconnect.
public struct ToDoDraft: Sendable, Identifiable {
    public let id = UUID()
    public private(set) var item: ToDo?
    var sent: (peer: UUID, item: ToDo)?

    public init(item: ToDo? = nil) { self.item = item }

    mutating func reconcile(with list: [ToDo]) {
        if let sent, let current = list.first(where: sent.item.matchesSavedFields) {
            // Retain this confirmed version if the next edit also loses its reply.
            item = current
        }
    }
}

public enum ToDoSaveResult: Sendable {
    case confirmed
    case unconfirmed(ToDoDraft, String)
}

struct ToDoChange {
    let draft: ToDoDraft
    let peer: UUID
    let title: String
    let important: Bool
    let completed: Bool
    let reply: CheckedContinuation<ToDoSaveResult, Never>

    func resolve(_ list: [ToDo], schedule: [ScheduledItem]) throws -> ToDoEdit {
        let item: ToDo
        if let base = draft.item ?? draft.sent?.item {
            item = try base.updating(title: title, important: important, completed: completed)
        } else {
            let used = Set(list.map(\.id)).union(schedule.map(\.id))
            item = try .make(title: title, important: important, excluding: used)
        }
        return ToDoEdit(draft: draft, peer: peer, item: item, reply: reply)
    }

    func reject(_ reason: String) {
        reply.resume(returning: .unconfirmed(draft, reason))
    }
}

struct ToDoEdit {
    enum Check { case confirmed, conflict, write }

    var draft: ToDoDraft
    let peer: UUID
    let item: ToDo
    let reply: CheckedContinuation<ToDoSaveResult, Never>

    func check(_ list: [ToDo], schedule: [ScheduledItem]) -> Check {
        let current = list.first { $0.id == item.id }
        if let sent = draft.sent, let current, sent.item.matchesSavedFields(current),
            item.matchesSavedFields(current)
        {
            return .confirmed
        }
        guard current == draft.item else { return .conflict }
        if let current, item.matchesSavedFields(current) { return .confirmed }
        if current == nil, schedule.contains(where: { $0.id == item.id }) { return .conflict }
        return .write
    }

    var submitted: Self {
        var next = self
        next.draft.sent = (peer, item)
        return next
    }

    func reject(_ reason: String) {
        reply.resume(returning: .unconfirmed(draft, reason))
    }
}

final class ToDoSync {
    enum Operation {
        case read
        case beforeSchedule([Appointment], [ScheduledItem])
        case checkEdit(ToDoChange)
        case checkDeletion([ToDo])
        case save(ToDoEdit)
        case verifyDeletion(Set<Int64>)
    }
    let operation: Operation
    var reader = ToDoReader()
    private let deadline = SessionDeadline()

    init(operation: Operation) { self.operation = operation }

    func armDeadline(in runtime: GlassesRuntime) {
        deadline.arm(after: .seconds(6)) { [weak runtime] in
            await runtime?.expireToDos()
        }
    }
}

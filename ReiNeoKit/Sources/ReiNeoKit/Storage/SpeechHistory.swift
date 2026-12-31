import Foundation
import SwiftData

public struct Conversation: Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable { case translation, captions, assistant, lifeLog }
    public struct Entry: Sendable, Identifiable, Equatable {
        public let id: String
        public let date: Date
        public let input: String
        public let output: String
    }

    public let id: UUID
    public let kind: Kind
    public let source: String?
    public let target: String?
    public let startedAt: Date
    public var entries: [Entry]
}

@Model
private final class SpokenTurn {
    @Attribute(.unique) var key: String
    var session: UUID
    var timestamp: Date
    var kind: String
    var source: String?
    var target: String?
    var input: String
    var output: String

    init(
        session: UUID, kind: Conversation.Kind, round: String, date: Date, input: String, output: String,
        settings: CaptionSettings? = nil
    ) {
        key = session.uuidString + "/" + round
        self.session = session
        self.kind = kind.rawValue
        timestamp = date
        self.input = input
        self.output = output
        source = settings?.source
        target = settings?.captionsOnly == true ? nil : settings?.target
    }
}

@ModelActor
actor SpeechHistory {
    static func open(directory: URL) throws -> SpeechHistory {
        var folder = directory
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        #if os(iOS)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: folder.path)
        #endif
        let schema = Schema([SpokenTurn.self])
        let config = ModelConfiguration(
            "Conversations", schema: schema, url: folder.appending(path: "Conversations.store"),
            cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        return SpeechHistory(modelContainer: container)
    }

    @discardableResult
    func saveCaption(_ line: CaptionLine, to session: UUID, settings: CaptionSettings, at date: Date) throws -> Bool {
        guard line.isComplete(captionsOnly: settings.captionsOnly) else { return false }
        return try store(
            SpokenTurn(
                session: session, kind: settings.captionsOnly ? .captions : .translation, round: line.id,
                date: date,
                input: line.original, output: settings.captionsOnly ? "" : line.translation, settings: settings))
    }

    @discardableResult
    func saveAnswer(question: String, answer: String, session: UUID, round: String, at date: Date) throws -> Bool {
        guard !question.isEmpty, !answer.isEmpty else { return false }
        return try store(
            SpokenTurn(
                session: session, kind: .assistant, round: round, date: date, input: question, output: answer))
    }

    @discardableResult
    func saveDictation(_ text: String, session: UUID, round: String, at date: Date) throws -> Bool {
        guard !text.isEmpty, !round.isEmpty else { return false }
        return try store(
            SpokenTurn(
                session: session, kind: .lifeLog, round: round, date: date, input: text, output: ""))
    }

    private func store(_ turn: SpokenTurn) throws -> Bool {
        let key = turn.key
        let filter = #Predicate<SpokenTurn> { $0.key == key }
        guard try modelContext.fetchCount(FetchDescriptor(predicate: filter)) == 0 else { return false }
        modelContext.insert(turn)
        try save()
        return true
    }

    func list(kind: Conversation.Kind? = nil) throws -> [Conversation] {
        var request = FetchDescriptor<SpokenTurn>(sortBy: [SortDescriptor(\.timestamp)])
        if let value = kind?.rawValue {
            request.predicate = #Predicate<SpokenTurn> { $0.kind == value }
        }
        try Task.checkCancellation()
        let items = try modelContext.fetch(request)
        var sessions: [UUID: Conversation] = [:]
        for item in items {
            guard let kind = Conversation.Kind(rawValue: item.kind) else { throw HistoryError.unavailable }
            let entry = Conversation.Entry(
                id: item.key, date: item.timestamp, input: item.input, output: item.output)
            sessions[
                item.session,
                default: Conversation(
                    id: item.session, kind: kind, source: item.source, target: item.target,
                    startedAt: item.timestamp, entries: [])
            ].entries.append(entry)
        }
        return sessions.values.sorted { $0.startedAt > $1.startedAt }
    }

    @discardableResult
    func delete(_ id: UUID) throws -> Conversation.Kind? {
        let predicate = #Predicate<SpokenTurn> { $0.session == id }
        let turns = try modelContext.fetch(FetchDescriptor(predicate: predicate))
        guard let first = turns.first else { return nil }
        guard let kind = Conversation.Kind(rawValue: first.kind) else { throw HistoryError.unavailable }
        for turn in turns { modelContext.delete(turn) }
        try save()
        return kind
    }

    private func save() throws {
        do { try modelContext.save() } catch {
            modelContext.rollback()
            throw error
        }
    }
}

enum HistoryError: LocalizedError {
    case unavailable, stillActive
    var errorDescription: String? {
        switch self {
        case .unavailable: "The conversation history on this iPhone couldn’t be opened."
        case .stillActive: "Finish the conversation before deleting it."
        }
    }
}

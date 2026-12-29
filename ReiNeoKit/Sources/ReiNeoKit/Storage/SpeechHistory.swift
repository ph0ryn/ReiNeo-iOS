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

    func saveCaption(_ line: CaptionLine, to session: UUID, settings: CaptionSettings, at date: Date) throws {
        guard line.final, !line.original.isEmpty, settings.captionsOnly || !line.translation.isEmpty else { return }
        try store(
            SpokenTurn(
                session: session, kind: settings.captionsOnly ? .captions : .translation, round: line.id,
                date: date,
                input: line.original, output: settings.captionsOnly ? "" : line.translation, settings: settings))
    }

    func saveAnswer(question: String, answer: String, session: UUID, round: String, at date: Date) throws {
        guard !question.isEmpty, !answer.isEmpty else { return }
        try store(
            SpokenTurn(
                session: session, kind: .assistant, round: round, date: date, input: question, output: answer))
    }

    func saveDictation(_ text: String, session: UUID, round: String, at date: Date) throws {
        guard !text.isEmpty, !round.isEmpty else { return }
        try store(
            SpokenTurn(
                session: session, kind: .lifeLog, round: round, date: date, input: text, output: ""))
    }

    private func store(_ turn: SpokenTurn) throws {
        let key = turn.key
        let filter = #Predicate<SpokenTurn> { $0.key == key }
        guard try modelContext.fetchCount(FetchDescriptor(predicate: filter)) == 0 else { return }
        modelContext.insert(turn)
        try save()
    }

    func list() throws -> [Conversation] {
        let items = try modelContext.fetch(FetchDescriptor<SpokenTurn>(sortBy: [SortDescriptor(\.timestamp)]))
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

    func delete(_ id: UUID) throws {
        let predicate = #Predicate<SpokenTurn> { $0.session == id }
        for turn in try modelContext.fetch(FetchDescriptor(predicate: predicate)) { modelContext.delete(turn) }
        try save()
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

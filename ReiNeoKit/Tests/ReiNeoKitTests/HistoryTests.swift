import Foundation
import Testing

@testable import ReiNeoKit

struct HistoryTests {
    @Test func eachSessionRetainsOnlyItsFinalResultsAcrossRestarts() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SpeechHistory.open(directory: directory)
        let translation = UUID()
        let assistant = UUID()
        let settings = CaptionSettings()
        let base = Date(timeIntervalSince1970: 1_900_000_000)
        let initial = CaptionLine(round: "one", original: "It", translation: "", final: false)
        let first = CaptionLine(round: "one", original: "It is", translation: "それは", final: true)
        let second = CaptionLine(round: "two", original: "Yes", translation: "はい", final: true)
        try await store.saveCaption(initial, to: translation, settings: settings, at: base)
        #expect(try await store.list().isEmpty)
        try await store.saveCaption(second, to: translation, settings: settings, at: base.addingTimeInterval(2))
        try await store.saveCaption(first, to: translation, settings: settings, at: base)
        try await store.saveCaption(first, to: translation, settings: settings, at: base)
        try await store.saveAnswer(
            question: "How far?", answer: "19 km", session: assistant, round: "one", at: base.addingTimeInterval(1))
        let reopened = try SpeechHistory.open(directory: directory)
        let sessions = try await reopened.list()
        #expect(sessions.count == 2)
        let captions = try #require(sessions.first(where: { $0.id == translation }))
        #expect(captions.kind == .translation)
        #expect(captions.entries.map(\.input) == ["It is", "Yes"])
        #expect(captions.source == settings.source && captions.target == settings.target)
        let ai = try #require(sessions.first(where: { $0.id == assistant }))
        #expect(ai.kind == .assistant)
        #expect(ai.entries.map(\.output) == ["19 km"])
        try await reopened.delete(assistant)
        #expect(try await reopened.list().map(\.id) == [translation])
    }

    @Test func cancelledHistoryLoadPropagatesCancellation() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = GlassesRuntime()
        await runtime.configureSpeechFixture(history: directory)
        let read = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runtime.conversations()
        }
        await #expect(throws: CancellationError.self) { try await read.value }
    }

    @Test func revisionsTrackOnlyPersistedChangesInEachKind() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = GlassesRuntime()
        await runtime.configureSpeechFixture(history: directory)
        let id = UUID()
        let start = Date(timeIntervalSince1970: 86_399)
        for (round, text) in [("1", "Early"), ("1", "Duplicate"), ("2", ""), ("3", "Late")] {
            await runtime.archive(.lifeLog) {
                try await $0.saveDictation(text, session: id, round: round, at: round == "1" ? start : start + 2)
            }
        }
        await runtime.archive(.assistant) {
            try await $0.saveAnswer(question: "Q", answer: "A", session: UUID(), round: "1", at: start)
        }
        let entries = try await runtime.conversations(kind: .lifeLog)
        #expect(entries.map(\.startedAt) == [start])
        #expect(entries.first?.entries.map(\.input) == ["Early", "Late"])
        #expect(await runtime.state.historyRevision == [.lifeLog: 2, .assistant: 1])
        try await runtime.deleteConversation(id)
        try await runtime.deleteConversation(id)
        #expect(await runtime.state.historyRevision == [.lifeLog: 3, .assistant: 1])
        #expect(try await runtime.conversations(kind: .lifeLog).isEmpty)
    }

    @Test func aFailedWriteReportsTheIssueWithoutChangingRevisions() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = GlassesRuntime()
        await runtime.configureSpeechFixture(history: directory)
        await runtime.archive(.assistant) { _ in throw WireError.malformed }
        #expect(try await runtime.conversations().isEmpty)
        #expect(await runtime.state.issue?.contains("couldn’t be saved") == true)
        #expect(await runtime.state.historyRevision.isEmpty)
    }
}

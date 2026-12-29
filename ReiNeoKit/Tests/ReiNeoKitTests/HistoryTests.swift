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
}

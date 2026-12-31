import Foundation
import Testing

@testable import ReiNeoKit

struct LocalStorageTests {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    func write(_ relative: String, bytes: Int) throws {
        let file = root.appending(path: relative)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 3, count: bytes).write(to: file)
    }
    func clean() { try? FileManager.default.removeItem(at: root) }

    @Test func missingLibrariesAreEmptyAndMeasuringDoesNotCreateThem() async throws {
        let sizes = try await LocalStorage.measure(in: root)
        #expect(sizes.total == 0)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func includesPartialRecordingsAndDatabaseSidecarsButNoUnrelatedFiles() async throws {
        defer { clean() }
        try write("Recordings/a/capture.part", bytes: 654)
        try write("Recordings/a/recording.json", bytes: 182)
        try write("Recordings/b/Recording.caf", bytes: 1234)
        try write("History/Conversations.store", bytes: 100)
        try write("History/Conversations.store-wal", bytes: 200)
        try write("History/Conversations.store-shm", bytes: 300)
        try write("MacLink/mac-link-v2.sqlite", bytes: 1200)
        try write("MacLink/mac-link-v2.sqlite-wal", bytes: 62)
        try write("Scripts/x.json", bytes: 54)
        try write("Walks/walk.json", bytes: 86)
        try write("other.json", bytes: 5000)
        let sizes = try await LocalStorage.measure(in: root)
        #expect(sizes[.recordings] == 2070)
        #expect(sizes[.history] == 600)
        #expect(sizes[.logs] == 1262)
        #expect(sizes[.scripts] == 54)
        #expect(sizes[.walks] == 86)
        #expect(sizes.total == 4072)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "Recordings/a/capture.part").path))
    }

    @Test func unreadableOrRedirectedLibraryDoesNotMaskOtherCategoriesOrPretendToBeEmpty() async throws {
        defer { clean() }
        try write("Walks", bytes: 1)
        try write("History/store", bytes: 2)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "Recordings"), withDestinationURL: root)
        try FileManager.default.createDirectory(
            at: root.appending(path: "Scripts"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "Scripts/link"), withDestinationURL: root)
        let sizes = try await LocalStorage.measure(in: root)
        #expect(sizes[.recordings] == nil)
        #expect(sizes[.walks] == nil)
        #expect(sizes[.scripts] == nil)
        #expect(sizes[.history] == 2)
        #expect(sizes[.logs] == 0)
        #expect(sizes.total == nil)
    }
}

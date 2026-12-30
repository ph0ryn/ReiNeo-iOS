import AVFoundation
import Foundation
import Testing

@testable import ReiNeoKit

// One 20 ms Opus silence frame with padding to match the glasses' 240-byte transport.
let opusSilence = Data([0xfb, 0x41, 235, 0xff, 0xfe]) + Data(repeating: 0, count: 235)

private extension RecordingLibrary {
    // Stay on the library actor until the last packet and the stop have both arrived.
    func fillQueueAndFinish(complete: Bool) throws -> RecordingSink {
        let sink = try begin(kind: .recording)
        let batch = try OpusBatch(opusSilence)
        for _ in 0..<128 { try sink.append(batch) }
        sink.finish(complete: complete)
        return sink
    }
}

struct RecordingLibraryTests {
    @Test(arguments: [true, false])
    func aFullQueuePreservesEveryAcceptedPacketAndTheFinalStatus(complete: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(directory: root)
        let capture = try await library.fillQueueAndFinish(complete: complete)
        let entry = try #require(try await capture.result.value)
        #expect(entry.duration == 2.56)
        #expect(entry.complete == complete)
        #expect(try await library.list() == [entry])
    }

    @Test func recoversWholePacketsFromAnInterruptedDraftOnNextLaunch() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let directory = root.appending(path: id.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let draft = SavedRecording(id: id, kind: .recording, started: .now)
        try JSONEncoder().encode(draft).write(to: directory.appending(path: "recording.json"))
        let bytes = opusSilence + opusSilence + opusSilence.prefix(10)
        try bytes.write(to: directory.appending(path: "capture.part"))
        let library = RecordingLibrary(directory: root)
        let items = try await library.list()
        #expect(items.first?.duration == 0.04)
        #expect(items.first?.complete == false)
        #expect(try await library.list() == items)
    }

    @Test(.timeLimit(.minutes(1)))
    func droppingTheProducerFinalizesTheDraft() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(directory: root)
        let result: Task<SavedRecording?, Error>
        do {
            let capture = try await library.begin(kind: .recording)
            try capture.append(OpusBatch(opusSilence))
            result = capture.result
        }
        let entry = try #require(try await result.value)
        #expect(!entry.complete)
        #expect(entry.duration == 0.02)
        #expect(try await library.list() == [entry])
    }

    @Test func validatesOpusBeforeAcceptingABatch() throws {
        let batch = try OpusBatch(opusSilence + opusSilence)
        #expect(batch.packets == 2)
        #expect(batch.samples == 640)
        #expect(throws: WireError.self) { try OpusBatch(opusSilence + Data([1])) }
        #expect(throws: WireError.self) { try OpusBatch(Data()) }
        #expect(throws: WireError.self) { try OpusBatch(Data([0xfb, 7]) + Data(count: 238)) }
        #expect(throws: WireError.self) { try OpusBatch(Data([0xfb, 0]) + Data(count: 238)) }
        #expect(try OpusBatch(Data([0x18]) + Data(count: 239)).samples == 960)
        #expect(try OpusBatch(Data([0x61]) + Data(count: 239)).samples == 320)
        #expect(try OpusBatch(Data([0x80]) + Data(count: 239)).samples == 40)
    }

    @Test func drainsSamplesStoresMarkersAndProducesPlayableCompressedAudio() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(directory: root)
        let capture = try await library.begin(kind: .recording)
        #expect(try await library.list().isEmpty)
        let chunk = try OpusBatch(opusSilence + opusSilence)
        for _ in 0..<10 { try capture.append(chunk) }
        try capture.mark()
        for _ in 0..<15 { try capture.append(chunk) }
        capture.finish(complete: true)
        let result = try await capture.result.value
        let entry = try #require(result)
        #expect(entry.complete)
        #expect(entry.duration == 1)
        #expect(entry.markers == [0.4])
        #expect(throws: RecordingError.self) { try capture.append(chunk) }
        let reopened = RecordingLibrary(directory: root)
        #expect(try await reopened.list() == [entry])
        let url = await reopened.audioURL(entry.id)
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatOpus)
        #expect(file.processingFormat.sampleRate == 16000)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32000))
        try file.read(into: pcm)
        #expect(pcm.frameLength == 16000)
        #expect(try AVAudioPlayer(contentsOf: url).duration == 1)
        try await reopened.delete(entry.id)
        #expect(try await reopened.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func disconnectKeepsOnlyReceivedPacketsAndEmptyAttemptsLeaveNothing() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(directory: root)
        let first = try await library.begin(kind: .recording)
        first.finish(complete: false)
        #expect(try await first.result.value == nil)
        let second = try await library.begin(kind: .recording)
        try second.append(OpusBatch(opusSilence))
        second.finish(complete: false)
        _ = try await second.result.value
        let items = try await library.list()
        #expect(items.count == 1)
        #expect(items.first?.duration == 0.02)
        #expect(items.first?.complete == false)
    }
}

import Foundation
import Testing

@testable import ReiNeoKit

struct RewindTests {
    func packet(_ n: Int, _ data: [UInt8], id: String = "r", end: Bool = false) throws -> Message {
        try Message(type: 1, object: ["id": id, "number": n, "frameCount": 2, "isFinish": end], data: Data(data))
    }

    @Test func arrivalsWithGapsProduceOnlyContiguousAudioAndNoAudioBeyondTheEnd() throws {
        var window = RewindWindow()
        func receive(_ n: Int, _ value: UInt8, last: Bool = false) throws -> [RewindPacket] {
            try window.accept(RewindPacket(packet(n, [value], end: last)))
        }
        #expect(try receive(2, 20, last: true).isEmpty)
        #expect(try receive(3, 3).isEmpty)
        #expect(try receive(1, 1, last: true).isEmpty)
        #expect(try receive(1, 9).isEmpty)
        #expect(try receive(1, 10).isEmpty)
        #expect(!window.finished)
        let batch = try receive(0, 0)
        #expect(batch.map(\.bytes) == [Data([0]), Data([10]), Data([20])])
        #expect(batch.map(\.end) == [false, false, true])
        #expect(window.finished)
        #expect(try receive(0, 2).isEmpty)
        #expect(try receive(2, 2, last: true).isEmpty)
        #expect(window.pendingBytes == 0)
    }

    @Test func aGapIsBoundedInEntriesAndBytesAndReplacementsAreCountedOnlyOnce() throws {
        var window = RewindWindow(maxCount: 2, maxBytes: 4)
        _ = try window.accept(RewindPacket(packet(3, [3, 3, 3])))
        _ = try window.accept(RewindPacket(packet(3, [3])))
        #expect(window.pendingBytes == 1)
        _ = try window.accept(RewindPacket(packet(2, [2, 2])))
        #expect(throws: RewindFailure.overflow) { try window.accept(RewindPacket(packet(1, [1]))) }
        #expect(throws: RewindFailure.overflow) { try window.accept(RewindPacket(packet(3, [3, 3, 3]))) }
        #expect(try window.accept(RewindPacket(packet(0, [0]))).map(\.number) == [0])
        #expect(try window.accept(RewindPacket(packet(1, [1]))).map(\.number) == [1, 2, 3])
    }

    @Test func theFirstPacketCountsAgainstTheBufferLimitWhileStartupIsPending() throws {
        var window = RewindWindow(maxCount: 2, maxBytes: 3)
        let first = try RewindPacket(packet(0, [1, 2]))
        #expect(try window.accept(first, hold: true).isEmpty)
        #expect(try window.accept(first, hold: true).isEmpty)
        #expect(window.pendingBytes == 2 && window.next == 0)
        #expect(throws: RewindFailure.overflow) {
            try window.accept(RewindPacket(packet(1, [3, 4])), hold: true)
        }
        #expect(try window.accept(RewindPacket(packet(1, [3])), hold: true).isEmpty)
        #expect(window.drain().map(\.number) == [0, 1])
        #expect(window.pendingBytes == 0 && window.next == 2)
    }

    @Test func malformedDataDoesNotSilentlyBecomeAFirstOrFinalPacket() throws {
        let invalid = [
            #"{"id":"","number":0,"isFinish":true}"#,
            #"{"id":"r","number":-1,"isFinish":false}"#,
            #"{"id":"r","number":"x","isFinish":false}"#,
            #"{"id":"r","number":true,"isFinish":true}"#,
            #"{"id":"r","number":0,"isFinish":"false"}"#,
        ]
        for text in invalid {
            #expect(throws: WireError.malformed) { try RewindPacket(Message(type: 1, text: text, data: Data([1]))) }
        }
        let last = try RewindPacket(Message(type: 1, text: #"{"id":"r","number":"0","isFinish":true}"#))
        #expect(last.number == 0)
        #expect(last.end)
    }

    @Test func textNumbersAreIndependentAndNormalCompletionIncludesATerminalStatus() throws {
        var replies = RewindText(id: "r")
        #expect(try replies.line(round: "x", text: "", final: false) == nil)
        let first = try #require(try replies.line(round: "x", text: "Hello", final: false))
        #expect(first.type == 2)
        #expect(try first.object()["status"] as? Int == 0)
        #expect(try first.object()["number"] as? Int == 0)
        let second = try #require(try replies.line(round: "x", text: "", final: true))
        #expect(try second.object()["text"] as? String == "Hello")
        #expect(try second.object()["isFinish"] as? Bool == false)
        let complete = try replies.finish()
        #expect(complete.map(\.type) == [2, 3])
        #expect(try complete[0].object()["number"] as? Int == 2)
        #expect(try complete[0].object()["isFinish"] as? Bool == true)
        #expect(try complete[0].object()["translation"] as? String == "")
        #expect(try complete[1].object()["code"] as? String == "200")
        #expect(try RewindText(id: "none").finish().map(\.type) == [3])
        #expect(try RewindFailure.overflow.message("r").object()["message"] as? String == "buffer_overflow")
    }

    @Test func crownWakeRequiresTheReportedFeatureAndPreservesHeadUpSettings() throws {
        var info = GlassesInfo()
        try info.apply(GlassesSettingsTests().settings)
        #expect(throws: DeviceChange.Issue.unsupported) { try DeviceChange.crownWake(6).message(for: info) }
        info.capabilities["small.recall.main"] = "1.0.0.0"
        let command = try DeviceChange.crownWake(6).message(for: info)
        let values = try command.object().nested("payload")?.nested("data")
        #expect(values as? [String: Int] == ["headup_switch": 1, "headup_degree": 20, "crown_switch": 6])
        info.capabilities["small.recall.main"] = "1.bad.0.0.0"
        #expect(!info.supportsRewind)
    }
}

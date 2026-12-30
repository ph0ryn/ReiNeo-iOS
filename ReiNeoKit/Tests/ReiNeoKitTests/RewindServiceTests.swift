import Foundation
import Testing

@testable import ReiNeoKit

struct RewindServiceTests {
    @Test func usesSeparateRequestAndBodyWithAnIndexedFinalPacket() throws {
        let stream = VoiceWire(service: .rewind("recent-42"), language: "ja-JP", account: "test")
        let setup = try Protobuf(stream.config())
        #expect(try setup.unsigned(1, as: UInt32.self) == 12)
        let request = try Protobuf(setup.bytes(7))
        let header = try Protobuf(request.bytes(1))
        #expect(try header.text(1) == stream.dialog)
        #expect(try header.text(3) == "test")
        let body = try Protobuf(request.bytes(2))
        #expect(try body.unsigned(1, as: UInt32.self) == 1)
        let config = try Protobuf(body.bytes(2))
        #expect(try config.text(1) == "ja-JP")
        #expect(try config.unsigned(3, as: UInt32.self) == 1)
        #expect(try config.unsigned(4, as: UInt32.self) == 16000)
        #expect(try Protobuf(config.bytes(6)).text(1) == "guest")
        #expect(try config.text(7) == "recent-42")

        let audio = try Protobuf(Protobuf(stream.audio(Data([3, 4]), index: 5, last: true)).bytes(7))
        let chunk = try Protobuf(audio.bytes(2))
        #expect(try chunk.unsigned(1, as: UInt32.self) == 2)
        let sample = try Protobuf(chunk.bytes(3))
        #expect(try sample.bytes(1) == Data([3, 4]))
        #expect(try sample.unsigned(3, as: UInt32.self) == 4)
        #expect(try chunk.unsigned(4, as: UInt32.self) == 1)
        #expect(stream.finish() == nil)
    }

    @Test func unwrapsNestedTranscriptionAndServiceCompletionSeparately() throws {
        let stream = VoiceWire(service: .rewind("test"), language: "en-US", account: "test")
        func reply(_ type: UInt8, lines: [String] = []) throws -> [VoiceEvent] {
            var body = Data([16, type])
            for line in lines {
                var item = Data()
                item.blob(3, Data(line.utf8))
                item.integer(4, UInt8(1))
                item.blob(5, Data(line.utf8))
                body.blob(3, item)
            }
            var response = Data()
            response.blob(2, body)
            var packet = Data([8, 12])
            packet.blob(6, response)
            return try stream.events(packet)
        }
        #expect(try reply(3) == [.ready])
        #expect(
            try reply(1, lines: ["a", "b"]) == [
                .dictation(round: "a", text: "a", final: true), .dictation(round: "b", text: "b", final: true),
            ])
        #expect(try reply(5) == [.finished])
    }

    @Test func theLastSliceDrainsBufferedAudioButRevocationDoesNot() async throws {
        let feed = AudioFeed(capacity: 3)
        #expect(feed.send(Data([1]), at: .now))
        #expect(feed.send(Data([2]), at: .now, last: true))
        #expect(!feed.send(Data([3]), at: .now))
        var reader = feed.makeAsyncIterator()
        #expect(try await reader.nextSample()?.last == false)
        #expect(try await reader.nextSample()?.last == true)
        #expect(try await reader.nextSample() == nil)
        let cut = AudioFeed(capacity: 3)
        #expect(cut.send(Data([1]), at: .now, last: true))
        cut.close()
        var revoked = cut.makeAsyncIterator()
        #expect(try await revoked.nextSample() == nil)
    }
}

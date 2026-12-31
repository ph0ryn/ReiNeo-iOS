import Foundation
import Testing

@testable import ReiNeoKit

struct AnswerWireTests {
    @Test func bothDirectionsUseOneLanguageAndNeverAskGlassesToStoreAudio() throws {
        let settings = AnswerSettings(language: "ja-JP", direction: .ahead, timeout: 8)
        let request = try AnswerWire.start("s", settings: settings)
        #expect(request.type == 1)
        let fields = try request.object()
        #expect(fields["trigger"] as? Int == 1)
        #expect(fields["force"] as? Bool == false)
        let config = try #require(fields["settings"] as? [String: Any])
        #expect(config["mode"] as? String == "conversation")
        #expect(config["source_language"] as? String == "ja-JP")
        #expect(config["target_language"] as? String == "ja-JP")
        #expect(config["direction"] as? String == "ahead")
        #expect(config["save_audio"] as? Bool == false)
        let response = try AnswerWire.result("s", code: 1, settings: settings)
        #expect(response.type == 2)
        #expect(try (response.object()["final_settings"] as? NSDictionary) == (config as NSDictionary))
        let timeout = try AnswerWire.display(nil, seconds: 8)
        #expect(timeout.type == 10)
        #expect(try timeout.object()["sid"] == nil)
        #expect(try (timeout.object()["settings"] as? [String: Int]) == ["display_timeout_sec": 8])
        #expect(throws: WireError.malformed) { try AnswerWire.display("s", seconds: 7) }
        #expect(throws: WireError.malformed) { try AnswerWire.start("s", settings: .init(language: "unknown")) }
    }

    @Test func answersAcceptConfirmationAndSessionSyncWithoutTreatingPausesAsStarts() throws {
        #expect(try AnswerEvent(Message(type: 1, object: ["sid": "s", "code": 33])) == .start("s", 33))
        #expect(try AnswerEvent(Message(type: 2, object: ["code": 1])) == .result(nil, 1))
        let resume = try Message(type: 11, object: ["sid": "s", "state": " Paused\n"])
        #expect(try AnswerEvent(resume) == .sync("s", paused: true))
        #expect(try AnswerEvent(AnswerWire.confirm("s", accepted: false)) == .confirmation("s", false))
        #expect(try AnswerEvent(AnswerWire.confirm("s", accepted: true)) == .confirmation("s", true))
        #expect(try AnswerEvent(CaptionWire.control("s", reason: 12)) == .pause("s"))
        #expect(try AnswerEvent(CaptionWire.control("s", reason: 13)) == .resume("s"))
        #expect(throws: WireError.malformed) { try AnswerEvent(Message(type: 1, object: ["sid": ""])) }
        #expect(throws: WireError.malformed) {
            try AnswerEvent(Message(type: 4, object: ["seq": 0], data: Data([1])))
        }
    }

    @Test func recognitionUsesTwoChannelsAndOnlyForwardsProactiveHints() throws {
        let wire = VoiceWire(service: .answers(streaming: true), language: "ja-JP", account: "user")
        let packet = try Protobuf(wire.config())
        #expect(try packet.unsigned(1, as: UInt32.self) == 1)
        let request = try Protobuf(packet.bytes(7))
        let config = try Protobuf(request.bytes(3))
        #expect(try config.unsigned(3, as: UInt32.self) == 2)
        #expect(try config.text(5) == "ja-JP")
        #expect(try config.text(6) == "MEETING_ASSISTANT")
        #expect(try config.unsigned(10, as: UInt32.self) == 1)
        let roles = try config.messages(7)
        #expect(try roles.map { try $0.text(1) } == ["host", "guest"])
        #expect(try roles.map { try $0.unsigned(2, as: UInt32.self) } == [0, 1])
        let audio = try Protobuf(Protobuf(wire.audio(Data([7]), index: 1)).bytes(7))
        #expect(try Protobuf(audio.bytes(4)).bytes(2) == Data([7]))
        #expect(try Protobuf(audio.bytes(1)).text(3) == "user")
        func response(_ type: UInt8, _ text: String, final: Bool = false) throws -> [VoiceEvent] {
            var hint = Data()
            hint.blob(1, Data(text.utf8))
            if final { hint.append(contentsOf: [16, 1]) }
            hint.blob(4, Data("h".utf8))
            var body = Data([16, type])
            body.blob(3, hint)
            var packet = Data([8, 1])
            packet.blob(6, body)
            return try wire.events(packet)
        }
        #expect(try response(3, "") == [.ready])
        #expect(try response(1, "I am talking.", final: true).isEmpty)
        #expect(
            try response(5, #"{"type":"question","question":"When?"}"#) == [
                .hint(.init(id: "h", question: "When?"))
            ])
        #expect(
            try response(5, #"{"type":"answer_delta","answer":"Today."}"#) == [
                .hint(.init(id: "h", answer: "Today."))
            ])
        #expect(try response(5, "", final: true) == [.hint(.init(id: "h", final: true))])
        #expect(
            try response(5, #"{"question":"When?","answer":"Today."}"#, final: true)
                == [.hint(.init(id: "h", question: "When?", answer: "Today.", final: true))])
        #expect(try response(5, "Today.", final: true) == [.hint(.init(id: "h", question: "Today.", final: true))])
        #expect(try response(4, "") == [.finished])
    }

    @Test func streamsQuestionsInOrderWithNoSplitUnicodeScalarsOrRepeatedQuestions() throws {
        var queue = HintBuffer(streaming: true)
        let first = String(repeating: "🌛", count: 50)
        #expect(try queue.receive(.init(id: "a", question: "One?")).isEmpty)
        #expect(try queue.receive(.init(id: "b", question: "Two?", answer: "Second", final: true)).isEmpty)
        let leading = try queue.receive(.init(id: "a", answer: first + "!"))
        #expect(leading == [AnswerPart(question: "One?", answer: first, segment: "a", final: true)])
        let json = try AnswerWire.text("s", leading[0]).object()
        #expect(json["mode"] as? Int == 4)
        #expect(json["status"] as? Int == 1)
        let content = try #require(json["content"] as? [String: Any])
        #expect(content["segment_id"] as? String == "a")
        #expect(content["keyword_info"] is NSNull)
        let rest = try queue.receive(.init(id: "a", final: true))
        #expect(
            rest == [
                .init(question: "", answer: "!", segment: "a", final: true),
                .init(question: "Two?", answer: "Second", segment: "b", final: true),
            ])
        #expect(try queue.receive(.init(id: "a", answer: "late", final: true)).isEmpty)
    }

    @Test func lateUpdateCannotReviveAnExpiredAnswer() throws {
        var queue = HintBuffer(streaming: true)
        let now = ContinuousClock.now
        _ = try queue.receive(.init(id: "a", answer: "part"), now: now)
        _ = try queue.receive(.init(id: "b", answer: "done", final: true), now: now)
        let parts = try queue.receive(.init(id: "a", answer: "late"), now: now.advanced(by: .seconds(15)))
        #expect(parts.map(\.answer) == ["part", "done"])
    }

    @Test func timeoutDrainsTheEarlierAnswerAndDropsAnUnansweredQuestion() throws {
        var queue = HintBuffer(streaming: true)
        let now = ContinuousClock.now
        _ = try queue.receive(.init(id: "a", question: "Q", answer: "part"), now: now)
        _ = try queue.receive(.init(id: "b", question: "Q2"), now: now)
        let parts = try queue.receive(
            .init(id: "c", question: "Q3", final: true), now: now.advanced(by: .seconds(16)))
        #expect(
            parts == [
                .init(question: "Q", answer: "part", segment: "a", final: true),
                .init(question: "Q3", answer: "", segment: "c", final: true),
            ])
        var simple = HintBuffer(streaming: false)
        let part = try #require(try simple.receive(.init(id: "", question: "Q", final: true)).first)
        let body = try AnswerWire.text("s", part).object()
        let content = try #require(body["content"] as? [String: Any])
        #expect(content["segment_id"] == nil)
        #expect(content["target_translation"] == nil)
        #expect(content["source_transcript"] as? String == "Q")
    }
}

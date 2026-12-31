import Foundation
import Testing

@testable import ReiNeoKit

struct CaptionProtocolTests {
    let sid = "session-1"
    @Test func acceptsAGlassesRequestWithoutAnInnerVersionAndReturnsCompleteSettings() throws {
        let json =
            #"{"sid":"session-1","trigger":2,"code":0,"force":false,"settings":{"mode":"classic"},"runtime":{}}"#
        let packet = try CaptionEvent(Message(type: 1, text: json))
        #expect(packet == .start(sid))
        let preferences = CaptionSettings(source: "en-US", target: "ja-JP", bilingual: true)
        let result = try CaptionWire.startResponse(sid, code: 1, settings: preferences)
        let body = try result.object()
        #expect(result.type == 2)
        #expect(body["sid"] as? String == sid && body["currentStep"] as? Int == 1000)
        #expect(body["stepSet"] as? [Int] == [1, 2, 3, 4, 5])
        let settings = try #require(try body.nested("final_settings"))
        #expect(settings["mode"] as? String == "bilingual")
        #expect(settings["language_pair_arrow"] as? String == "one-way")
        #expect(
            settings["source_language"] as? String == "en-US" && settings["target_language"] as? String == "ja-JP")
        let runtime = try #require(try body.nested("runtime"))
        #expect(runtime["recent_source_languages"] as? [String] == [])
        #expect(runtime["shortcut_action"] as? String == "pickup")
        let start = try CaptionWire.start(sid, settings: preferences).object()
        #expect(start["trigger"] as? Int == 1 && start["audio_source"] == nil)
        #expect(start.integer("code") == 1 && start.integer("currentStep") == 1000)
        #expect(start["stepSet"] as? [Int] == [1, 2, 3, 4, 5])
        #expect(start["final_settings"] == nil)
        let transcription = try CaptionWire.start(sid, settings: .init(transcribing: "en-US")).object()
        #expect(transcription["stepSet"] as? [Int] == [4, 5])
        #expect(transcription.integer("currentStep") == 1000 && transcription.integer("code") == 1)
        let captionSettings = try #require(try transcription.nested("settings"))
        #expect(captionSettings["mode"] as? String == "title")
        #expect(captionSettings["source_language"] as? String == "en-US")
        #expect(captionSettings["target_language"] as? String == "")
        #expect(throws: (any Error).self) { try CaptionEvent(Message(type: 1, object: ["sid": "", "trigger": 2])) }
    }

    @Test func aRevisionAndSequenceIdentifyAudioBeforeItCanReachAnyConsumer() throws {
        var stream = CaptionStream(sid: sid)
        func frame(_ seq: Int, _ revision: Int, _ name: String = "session-1") throws -> CaptionEvent {
            try CaptionEvent(
                Message(
                    type: 14, object: ["sid": name, "seq": seq, "stream_revision": revision], data: Data([1, 2, 3]))
            )
        }
        #expect(try stream.accept(frame(3, 1)) == Data([1, 2, 3]))
        #expect(try stream.accept(frame(3, 1)) == nil)
        #expect(try stream.accept(frame(2, 1)) == nil)
        #expect(try stream.accept(frame(4, 1, "old")) == nil)
        #expect(try stream.accept(frame(1, 2)) != nil)
        #expect(try stream.accept(frame(5, 1)) == nil)
        #expect(stream.revision == 2)
    }

    @Test func partialTextReusesTheSameSegmentAndFinalTextSealsIt() throws {
        var stream = CaptionStream(sid: sid)
        let partial = CaptionLine(round: "one", original: "H", translation: "", final: false)
        let firstMessage = try stream.render(partial, bilingual: true)
        let first = try Message(decoding: #require(firstMessage))
        #expect(first.type == 12)
        let next = try CaptionEvent(
            Message(type: 14, object: ["sid": sid, "seq": 0, "stream_revision": 1], data: Data([1])))
        _ = stream.accept(next)
        let final = CaptionLine(round: "one", original: "Hello", translation: "こんにちは", final: true)
        let lastMessage = try stream.render(final, bilingual: true)
        let last = try Message(decoding: #require(lastMessage))
        let body = try last.object()
        #expect(last.type == 16 && body["display_mode"] as? Int == 2 && body["status"] as? Int == 1)
        #expect(try body.nested("content")?["segment_id"] as? Int == 1)
        #expect(try stream.render(partial, bilingual: true) == nil)
        #expect(try stream.render(final, bilingual: true) == nil)
        let line = CaptionLine(round: "two", original: "Yes", translation: "はい", final: true)
        let classicMessage = try stream.render(line, bilingual: false)
        let classic = try Message(decoding: #require(classicMessage))
        #expect(classic.type == 15)
        #expect(try classic.object().nested("content")?["target_translation"] as? String == "はい")
        #expect(try body.nested("content")?["source_transcript"] as? String == final.original)
        #expect(try body.nested("content")?["target_translation"] as? String == final.translation)
        #expect(try classic.object().nested("content")?["source_transcript"] as? String == line.original)
        #expect(stream.confirmed == [final.id, line.id])
        let third = CaptionLine(round: "three", original: "New", translation: "", final: false)
        let nextSegment = try Message(decoding: #require(try stream.render(third, bilingual: true)))
        #expect(try nextSegment.object().nested("content")?["segment_id"] as? Int == 2)
    }

    @Test func controlsAndAssistantWakesRecognizeDedicatedAndSharedInput() throws {
        #expect(try CaptionEvent(CaptionWire.control(sid, reason: 8)) == .pause(sid))
        #expect(try CaptionEvent(CaptionWire.control(sid, reason: 9)) == .resume(sid))
        #expect(try CaptionEvent(CaptionWire.control(sid, reason: 2)) == .stop(sid))
        #expect(try AssistantEvent(Message(type: 1, object: ["rc": 1])) == .prepare)
        #expect(try AssistantEvent(Message(type: 1, object: ["rc": 3])) == .wake(nil))
        #expect(try AssistantEvent(Message(type: 1, object: ["rc": 7, "mode": 2])) == .wake(.captions))
        #expect(
            try AssistantEvent(Message(type: 1, object: ["rc": 7, "mode": 2, "linkType": 3])) == .wake(.captions))
        #expect(throws: WireError.self) { try AssistantEvent(Message(type: 1, object: ["rc": 3, "linkType": 1])) }
        #expect(throws: WireError.self) { try AssistantEvent(Message(type: 1, object: ["rc": 3, "linkType": 8])) }
        #expect(throws: WireError.self) { try AssistantEvent(Message(type: 1, object: ["rc": 7, "mode": true])) }
        #expect(throws: WireError.self) { try AssistantEvent(Message(type: 1, object: ["rc": 7, "mode": 4])) }
        let data = Data(repeating: 9, count: 480)
        #expect(try AssistantEvent(Message(type: 3, data: data)) == .audio(data))
        #expect(try AssistantWire.asr("test", final: true).object()["final"] as? Bool == true)
    }

    @Test(arguments: [false, true])
    func assistantRoutesBothAnswerDeltasAndTheFinalMessageToChat(final: Bool) throws {
        let text = final ? "" : "5"
        let answer = try AssistantWire.answer(
            sid: sid, round: "1", question: "2 + 3?", text: text, final: final)
        let body = try answer.object()
        #expect(answer.type == 32)
        #expect(body["sub"] as? String == "workflow")
        #expect(body["domain"] as? String == "chat")
        #expect(body["intent"] as? String == "chat")
        let content = try #require(try body.nested("answer"))
        #expect(content["text"] as? String == text)
        #expect(content["isFinal"] as? Bool == final)
    }
}

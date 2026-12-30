import Foundation
import Testing

@testable import ReiNeoKit

struct VoiceWireTests {
    private let options = CaptionSettings(source: "en-US", target: "ja-JP", bilingual: true)
    private let data = Data(0...239)

    private func downstream(_ stream: VoiceWire, body: Data, code: String = "0", other: String? = nil) -> Data {
        var packet = Data()
        packet.integer(1, stream.service.number)
        packet.blob(2, Data(stream.dialog.utf8))
        packet.blob(3, Data(code.utf8))
        packet.blob(6, body)
        packet.blob(8, Data((other ?? stream.session).utf8))
        return packet
    }

    @Test func translationSendsRawOpusAndTheConfiguredLanguagePair() throws {
        let service = VoiceService.translation(
            options, TranslationEngine(vendor: "SONIOX", access: .direct, token: ""))
        let stream = VoiceWire(service: service, language: "ja-JP", account: "demo")
        let start = try Protobuf(stream.config())
        #expect(try start.unsigned(1, as: UInt32.self) == 6)
        #expect(try start.bytes(2).isEmpty)
        #expect(try start.text(3) == stream.dialog && stream.dialog != stream.session)
        #expect(try start.text(4).hasPrefix("TR_"))
        let body = try Protobuf(start.bytes(7))
        #expect(try body.unsigned(1, as: UInt32.self) == 1)
        let setup = try Protobuf(body.bytes(2))
        #expect(try setup.text(1) == "en-US")
        #expect(try setup.text(2) == "ja-JP")
        #expect(try setup.unsigned(3, as: UInt32.self) == 1)
        #expect(try setup.unsigned(4, as: UInt32.self) == 16000)
        #expect(try setup.text(12) == "SONIOX")
        #expect(try setup.text(13) == "partial")
        #expect(try setup.text(7) == stream.dialog)
        #expect(try body.bytes(2).suffix(2) == Data([0x78, 0]))
        let audio = try Protobuf(stream.audio(data, index: 1))
        let frame = try Protobuf(audio.bytes(7))
        #expect(try frame.unsigned(1, as: UInt32.self) == 2)
        let input = try Protobuf(frame.bytes(3))
        #expect(try input.bytes(1) == data)
        #expect(input.onlyField == 1)
        #expect(try start.text(4) != audio.text(4))
        #expect(try Protobuf(stream.audio(data, index: 2)).text(9) == stream.session)
        let close = try Protobuf(#require(stream.finish()))
        #expect(try close.bytes(7) == Data([0x08, 0x03]))
    }

    @Test func captionsUseTranslationRequestNumbersAndOmitTheCatalogMode() throws {
        let wire = VoiceWire(
            service: .translation(.init(transcribing: "ja-JP"), .init(vendor: "ASR", access: .direct, token: "")),
            language: "ja-JP", account: "test")
        let body = try Protobuf(Protobuf(wire.config()).bytes(7))
        #expect(try body.unsigned(1, as: UInt32.self) == 1)
        let config = try Protobuf(body.bytes(2))
        #expect(try config.text(1) == "ja-JP")
        #expect(try config.text(2) == "ja-JP")
        #expect(try config.bytes(9).isEmpty)
        let frame = try Protobuf(Protobuf(wire.audio(data, index: 1)).bytes(7))
        #expect(try frame.unsigned(1, as: UInt32.self) == 2)
        #expect(try Protobuf(frame.bytes(3)).bytes(1) == data)
    }

    @Test func repeatedTranslationsAreKeptInOrderAndStaleOrFailedRepliesAreNotReady() throws {
        let stream = VoiceWire(
            service: .translation(options, .init(vendor: "SONIOX", access: .direct, token: "")), language: "en-US",
            account: "a")
        let ready = Data([16, 3])
        #expect(try stream.events(downstream(stream, body: ready)) == [.ready])
        #expect(try stream.events(downstream(stream, body: ready, other: "old")).isEmpty)
        #expect(throws: VoiceFailure.rejected) { try stream.events(downstream(stream, body: ready, code: "72001")) }
        var response = Data([16, 1])
        for round in ["a", "b"] {
            var body = Data()
            body.blob(3, Data("Hello".utf8))
            body.integer(4, UInt32(1))
            body.blob(5, Data(round.utf8))
            body.blob(6, Data("こんにちは".utf8))
            response.blob(3, body)
        }
        let events = try stream.events(downstream(stream, body: response))
        #expect(
            events
                == ["a", "b"].map {
                    .caption(CaptionLine(round: $0, original: "Hello", translation: "こんにちは", final: true))
                })
    }

    @Test func recognitionAndAssistantUseDistinctAudioAndConfigurationMessages() throws {
        let asr = VoiceWire(service: .recognition, language: "ja-JP", account: "a")
        let body = try Protobuf(Protobuf(asr.config()).bytes(7))
        #expect(try Protobuf(body.bytes(1)).text(4) == "ja-JP")
        #expect(try Protobuf(body.bytes(3)).text(5) == "ja-JP")
        #expect(try Protobuf(Protobuf(Protobuf(asr.audio(data, index: 1)).bytes(7)).bytes(4)).bytes(2) == data)
        let ai = VoiceWire(service: .assistant, language: "ja-JP", account: "a")
        #expect(try ai.events(downstream(ai, body: Data())) == [.ready])
        #expect(try ai.events(downstream(asr, body: Data())).isEmpty)
        #expect(throws: VoiceFailure.rejected) { try ai.events(downstream(ai, body: Data(), code: "401")) }
        #expect(try Protobuf(Protobuf(Protobuf(ai.audio(data, index: 1)).bytes(7)).bytes(3)).bytes(1) == data)
    }
}

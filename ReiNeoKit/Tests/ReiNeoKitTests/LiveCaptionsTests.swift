import Foundation
import Testing

@testable import ReiNeoKit

extension GlassesRuntime {
    func setCaptionUpdatesForTest(_ enabled: Bool) { state.speech.preferences.captionInterimText = enabled }
}

struct LiveCaptionsTests {
    @Test func finalOnlyCaptionsRequestStableResultsAndIgnoreUnexpectedPartials() async throws {
        let fixture = SpeechRuntimeTests()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let g = try await fixture.setup()
        await g.runtime.setCaptionUpdatesForTest(false)
        try await g.receive(19, start.encoded)
        let run = try await fixture.service.call(0)
        guard case .translation(let options) = run.plan else {
            Issue.record("Wrong voice service")
            return
        }
        let voice = VoiceWire(
            service: .translation(options, .init(vendor: "AZURE", access: .direct, token: "")), language: "ja-JP",
            account: "account")
        let config = try Protobuf(Protobuf(Protobuf(voice.config()).bytes(7)).bytes(2))
        #expect(try config.text(13) == "stable")
        await run.emit(.ready)
        let partial = CaptionLine(round: "1", original: "こん", translation: "", final: false)
        #expect(await !run.publishes(.caption(partial), in: g.runtime))
        #expect(await g.runtime.state.speech.translation?.line == nil)
        await run.emit(.caption(.init(round: "1", original: "こんにちは", translation: "", final: true)))
        #expect(await g.runtime.state.speech.translation?.line?.original == "こんにちは")
        _ = try await g.runtime.conversations()
        #expect(await !run.publishes(.caption(partial), in: g.runtime))
        await g.runtime.stopTranslation()
        #expect(try await g.runtime.conversations().first?.entries.count == 1)
    }

    private let settings = CaptionSettings(transcribing: "ja-JP")
    private let start = Message(
        type: 1, text: #"{"sid":"subtitles","trigger":2,"settings":{"mode":"transcription"}}"#)

    @Test func glassesTitleModeReturnsPlainTextInTheSelectedVoiceLanguage() async throws {
        let fixture = SpeechRuntimeTests()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let g = try await fixture.setup()
        _ = try await g.messages(on: 19)
        let request = try Message(
            type: 1,
            object: [
                "sid": "captions", "trigger": 2, "code": 1, "force": false,
                "settings": [
                    "mode": "title", "direction": "ahead", "source_language": "en-US",
                    "target_language": "zh-CN", "save_audio": false,
                ],
                "runtime": [:],
            ])
        try await g.receive(19, request.encoded)
        let reply = try #require(try await g.messages(on: 19).first)
        #expect(reply.type == 2)
        let body = try reply.object()
        #expect(body["sid"] as? String == "captions")
        #expect(body.integer("code") == 1)
        let effective = try #require(try body.nested("final_settings"))
        #expect(effective["mode"] as? String == "title")
        #expect(effective["source_language"] as? String == "ja-JP")
        #expect(effective["target_language"] as? String == "")
        let run = try await fixture.service.call(0)
        #expect(run.plan == .translation(settings))
        await run.emit(.ready)
        let audio = try Message(
            type: 14, object: ["sid": "captions", "seq": 0, "stream_revision": 7], data: Data([1]))
        try await g.receive(19, audio.encoded)
        for (text, final) in [("こん", false), ("こんにちは", true)] {
            await run.emit(.caption(.init(round: "1", original: text, translation: "", final: final)))
            let result = try #require(try await g.messages(on: 19).first)
            #expect(result.type == 15)
            let fields = try result.object()
            #expect(fields["sid"] as? String == "captions")
            #expect(fields.integer("stream_revision") == 7)
            #expect(fields.integer("mode") == 3)
            #expect(fields.integer("status") == (final ? 1 : 0))
            #expect(fields["display_mode"] == nil && fields["mode_revision"] == nil)
            let content = try #require(try fields.nested("content"))
            #expect(content["source_transcript"] as? String == text)
            #expect(content["target_translation"] as? String == "")
            #expect(content["keyword_info"] as? String == "")
            #expect(content["segment_id"] == nil)
        }
        await g.runtime.stopTranslation()
        #expect(try await g.runtime.conversations().first?.entries.count == 1)
    }

    @Test func malformedOrAmbiguousStartsCannotChooseTheMorePermissiveSetting() throws {
        for fields in [
            #""settings":[] "#,
            #""settings":{"mode":1}"#,
            #""business":"other","settings":{"mode":"transcription"}"#,
            #""business":"transcription","settings":{"mode":"classic"}"#,
            #""business":"translation","settings":{"mode":"transcription"}"#,
            #""business":"translation","settings":{"mode":"title"}"#,
            #""audio_source":"unsupported""#,
        ] {
            let request = Message(type: 1, text: #"{"sid":"s","trigger":2,\#(fields)}"#)
            #expect(throws: WireError.self) { try CaptionEvent(request) }
        }
        let caption = Message(type: 1, text: #"{"sid":"s","trigger":2,"business":"transcription"}"#)
        #expect(try CaptionEvent(caption) == .start("s", captionsOnly: true))
    }

    @Test(arguments: ["interimText", "direction", "captionsOnly"])
    func captionSettingsRequireAllDisplayFields(missing: String) throws {
        let data = try JSONEncoder().encode(CaptionSettings(transcribing: "ja-JP", interimText: false))
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields.removeValue(forKey: missing)
        let incomplete = try JSONSerialization.data(withJSONObject: fields)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(CaptionSettings.self, from: incomplete) }
    }

    @Test func captionSettingsUseOneLanguageAndPersistDisplayChoices() throws {
        var preferences = SpeechPreferences()
        preferences.captionInterimText = false
        let data = try JSONEncoder().encode(preferences)
        let restored = try JSONDecoder().decode(SpeechPreferences.self, from: data)
        #expect(restored == preferences)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(fields.keys) == ["translation", "captionInterimText", "captionDirection"])
        #expect(!CaptionSettings(source: "en-US", target: "en-US").valid)
        #expect(settings.valid)
        #expect(settings.captionsOnly)
        #expect(try CaptionEvent(start) == .start("subtitles", captionsOnly: true))
        let bad = Message(type: 1, text: #"{"sid":"s","trigger":2,"settings":{"mode":"conversation"}}"#)
        #expect(throws: WireError.unsupported) { try CaptionEvent(bad) }
        let reply = try CaptionWire.startResponse("s", code: 1, settings: settings).object()
        #expect(reply["stepSet"] as? [Int] == [4, 5])
        let body = try #require(try reply.nested("final_settings"))
        #expect(body["mode"] as? String == "title")
        #expect(body["language_pair_arrow"] == nil)
        #expect(body["source_language"] as? String == "ja-JP")
    }

    @Test func originalOnlyLinesAreFinalInTranscriptionAndNeverInTranslation() throws {
        let line = CaptionLine(round: "1", original: "おはよう", translation: "", final: true)
        var stream = CaptionStream(sid: "s")
        let first = try Message(decoding: #require(try stream.render(line, bilingual: false, captionsOnly: true)))
        #expect(first.type == 5)
        #expect(try first.object()["mode"] as? Int == 3)
        #expect(try first.object()["status"] as? Int == 1)
        #expect(try first.object()["display_mode"] == nil)
        #expect(try first.object().nested("content")?["keyword_info"] as? String == "")
        #expect(try stream.render(line, bilingual: false, captionsOnly: true) == nil)
        var translation = CaptionStream(sid: "t")
        let other = try Message(decoding: #require(try translation.render(line, bilingual: true)))
        #expect(try other.object()["mode"] as? Int == 1)
        #expect(try other.object()["status"] as? Int == 0)
    }

    @Test func separateServiceModeSelectsTheTranscriptionEngine() throws {
        let catalog = Data(
            #"{"code":0,"data":{"default":{"TRANSCRIPTION":"SONIOX_ASR","TRANSLATION":"SONIOX"}}}"#.utf8)
        let route = Data(
            #"{"code":0,"data":{"translationEndpoint":["https://xr-api-eu-p.rayneo.com"],"accessMode":"DIRECT"}}"#
                .utf8)
        let options = try CloudAccount.response(catalog, business: true, failure: .invalidResponse)
        let vendor = try TranslationRoute.vendor(options, mode: settings.serviceMode)
        let resolved = try CloudAccount.response(route, business: true, failure: .invalidResponse)
        let decision = try TranslationRoute(vendor: vendor, resolved: resolved)
        #expect(decision.engine.vendor == "SONIOX_ASR")
        let stream = VoiceWire(
            service: .translation(settings, decision.engine), language: "ja-JP", account: "account")
        let config = try Protobuf(Protobuf(Protobuf(stream.config()).bytes(7)).bytes(2))
        #expect(try config.text(1) == "ja-JP")
        #expect(settings.serviceMode == "TRANSCRIPTION")
        #expect(try config.bytes(9).isEmpty)
        #expect(try config.text(12) == "SONIOX_ASR")
    }

    @Test func captionsUseTheSelectedVoiceLanguageWithoutStartingTranslation() async throws {
        let fixture = SpeechRuntimeTests()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let g = try await fixture.setup()
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await fixture.service.calls.isEmpty)
        try await g.receive(19, start.encoded)
        let run = try await fixture.service.call(0)
        #expect(run.plan == .translation(settings))
        await run.emit(.ready)
        await run.emit(.caption(.init(round: "1", original: "おはよう", translation: "", final: true)))
        #expect(await g.runtime.state.speech.translation?.settings.captionsOnly == true)
        await g.runtime.stopTranslation()
        let history = try await g.runtime.conversations()
        #expect(history.first?.kind == .captions)
        #expect(history.first?.target == nil)
        #expect(history.first?.entries.first?.input == "おはよう")
        #expect(history.first?.entries.first?.output == "")
    }
}

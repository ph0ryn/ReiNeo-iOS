import Foundation
import Testing

@testable import ReiNeoKit

struct CaptionSetupTests {
    @Test func progressIsScopedToTheCurrentConnectionAndRequiresAVersionAndAState() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        try await g.receive(
            19, Message(type: 162, object: ["business": "transcription", "currentStep": 1000]).encoded)
        try await g.receive(19, Message(type: 162, object: ["business": "transcription", "version": 1]).encoded)
        #expect(await g.runtime.state.speech.setup.isComplete(captionsOnly: true) == nil)
        try await g.receive(
            19,
            Message(
                type: 162,
                object: [
                    "business": "transcription", "version": 1, "completedInfo": ["version": 1, "stepSet": [4, 5]],
                ]
            ).encoded)
        #expect(await g.runtime.state.speech.setup.isComplete(captionsOnly: true) == true)
        #expect(await g.runtime.state.speech.setup.isComplete(captionsOnly: false) == nil)
        await g.runtime.handle(.closed(g.id, "Offline"))
        #expect(await g.runtime.state.speech.setup.isComplete(captionsOnly: true) == nil)
    }

    @Test func setupProgressIsReadOncePerModeWithoutOpeningAStreamOrChangingSettings() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        let old = try CapabilityPacket.response("OK", ["small.aisubtitle.segment": "1.3.9.9"]).encoded()
        try await g.receive(6, old)
        #expect(try await g.messages(on: 19).isEmpty)
        let support = try CapabilityPacket.response("OK", ["small.aisubtitle.segment": "1.4.0.1"]).encoded()
        try await g.receive(6, support)
        let queries = try await g.messages(on: 19)
        #expect(queries.map(\.type) == [161, 161])
        let modes = try queries.compactMap { try $0.object()["business"] as? String }
        #expect(Set(modes) == ["translation", "transcription"])
        for message in queries {
            let query = try message.object()
            #expect(query["version"] as? Int == 1)
            #expect(query["sid"] == nil)
        }
        try await g.receive(6, support)
        #expect(try await g.messages(on: 19).isEmpty)
        #expect(await g.runtime.state.speech.translation == nil)
    }

    @Test func setupResponsesCannotStartAudioOrOverrideUserPreferences() async throws {
        let f = SpeechRuntimeTests()
        let g = try await f.setup(signedIn: false)
        _ = try await g.messages(on: 19)
        let settings = await g.runtime.state.speech.preferences
        let progress = try Message(
            type: 162,
            object: ["version": 1, "business": "translation", "currentStep": 1000, "stepSet": [1, 2, 3, 4, 5]])
        try await g.receive(19, progress.encoded)
        try await g.receive(
            19,
            Message(
                type: 163,
                object: [
                    "version": 1, "businessid": "translation", "currentStep": 1000, "stepSet": [1, 2, 3, 4, 5],
                    "sourceLanguage": "de-DE", "targetLanguage": "fr-FR",
                ]
            ).encoded)
        let replies = try await g.messages(on: 19)
        let rejected = try #require(replies.first)
        #expect(rejected.type == 164)
        #expect(try rejected.object()["code"] as? Int == 2)
        #expect(try rejected.object()["business"] as? String == "translation")
        try await g.receive(19, f.start.encoded)
        #expect(await g.runtime.state.speech.preferences == settings)
        #expect(await g.runtime.state.speech.translation == nil)
    }

    @Test func captionSetupDependsOnTheSelectedVoiceLanguage() async throws {
        let f = SpeechRuntimeTests()
        let g = try await f.setup()
        _ = try await g.messages(on: 19)
        for mode in ["translation", "transcription"] {
            try await g.receive(
                19, Message(type: 161, object: ["sid": "abc", "business": mode, "version": 1]).encoded)
            let results = try await g.messages(on: 19)
            let first = try #require(results.first)
            #expect(first.type == 162)
            let body = try first.object()
            #expect(body["business"] as? String == mode && body["sid"] as? String == "abc")
            #expect(body["currentStep"] as? Int == 1000)
            #expect(body["stepSet"] as? [Int] == (mode == "translation" ? [1, 2, 3, 4, 5] : [4, 5]))
        }
        await g.runtime.simulateVoiceLanguageRestore(nil)
        try await g.receive(19, Message(type: 161, object: ["business": "transcription", "version": 1]).encoded)
        let reply = try #require(try await g.messages(on: 19).first)
        #expect(try reply.object()["currentStep"] as? Int == 0)
        #expect(await f.service.calls.isEmpty)
    }
}

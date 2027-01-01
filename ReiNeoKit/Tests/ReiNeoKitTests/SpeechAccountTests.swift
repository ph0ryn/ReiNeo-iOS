import Foundation
import Testing

@testable import ReiNeoKit

struct SpeechAccountTests {
    private let suite = "ReiNeoTests." + UUID().uuidString

    private func makeRuntime(service: SpeechService = SpeechService()) throws -> GlassesRuntime {
        let cloud = RayNeoCloud(client: CloudTests().credentials) { _ in throw CloudError.cancelled }
        let settings = try #require(UserDefaults(suiteName: suite))
        return GlassesRuntime(voice: service.client, cloud: cloud, defaults: settings)
    }

    private func removePreferences() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    @Test func incompleteTranslationPreferencesRequireReview() async throws {
        defer { removePreferences() }
        let settings = try #require(UserDefaults(suiteName: suite))
        let incomplete = Data("""
            {"captionInterimText":false,"captionDirection":"ahead",
             "translation":{"source":"de-DE","target":"it-IT","bilingual":true}}
            """.utf8)
        settings.set(incomplete, forKey: "speech.preferences")
        let runtime = try makeRuntime()
        await runtime.restoreSpeech()
        #expect(await runtime.state.speech.issue != nil)
        #expect(await runtime.state.speech.preferences == SpeechPreferences())
    }

    @Test func rapidPreferenceEditsAndLanguageSwapsPreserveSiblingFields() async throws {
        defer { removePreferences() }
        let runtime = try makeRuntime()
        async let captions: Void = runtime.updateSpeech(\.captionInterimText, to: false)
        async let translation: Void = runtime.updateSpeech(\.translation.direction, to: .ahead)
        _ = await (captions, translation)
        await runtime.chooseTranslationLanguage("de-DE", source: true)
        await runtime.swapTranslationLanguages()
        await runtime.chooseTranslationLanguage("de-DE", source: true)
        let restored = try makeRuntime()
        await restored.restoreSpeech()
        let settings = await restored.state.speech.preferences
        #expect(!settings.captionInterimText)
        #expect(settings.translation.direction == .ahead)
        #expect(settings.translation.source == "de-DE")
        #expect(settings.translation.target == "ja-JP")
    }

    @Test func languageSettingsCanChangeOfflineWithoutStartingAudio() async throws {
        defer { removePreferences() }
        let runtime = try makeRuntime()
        #expect(await runtime.speechCapabilities.isEmpty)
        #expect(await runtime.state.recordingControls == .disconnected)
        var choices = SpeechPreferences()
        choices.translation = CaptionSettings(source: "de-DE", target: "it-IT")
        await runtime.updateSpeech(\.translation, to: choices.translation)
        let restored = try makeRuntime()
        await restored.restoreSpeech()
        #expect(await restored.state.speech.preferences == choices)
        #expect(await restored.state.speech.translation == nil)
        #expect(await restored.state.speech.assistant == nil)
        #expect(await restored.speechCapabilities.isEmpty)
    }

    @Test func signingOutStopsCloudAudioAndKeepsLocalRecordingAndLanguageChoices() async throws {
        defer { removePreferences() }
        let service = SpeechService()
        let runtime = try makeRuntime(service: service)
        let g = ConnectedGlasses(runtime: runtime)
        try await g.connect()
        await runtime.configureSpeechFixture(history: .temporaryDirectory)
        try await RecordingRuntimeTests().reportRecorder(to: g)
        var choices = SpeechPreferences()
        choices.translation = CaptionSettings(source: "de-DE", target: "fr-FR")
        await runtime.updateSpeech(\.translation, to: choices.translation)
        try await g.receive(13, Message(type: 161).encoded)
        let lifeLog = try await service.call(0)
        await lifeLog.emit(.ready)
        #expect(await runtime.state.lifeLog.phase == .transcribing)
        #expect(await runtime.speechCapabilities["app.aisubtitle.segment"] != nil)
        #expect(await runtime.speechCapabilities["app.conversationassist.main"] != nil)
        try await runtime.logout()
        let signedOut = await runtime.state
        #expect(signedOut.account.email == nil)
        #expect(await runtime.speechCapabilities.isEmpty)
        #expect(signedOut.translationControls(captionsOnly: false).blocker != nil)
        #expect(signedOut.answerControls.blocker != nil)
        #expect(!lifeLog.feed.isOpen)
        #expect(signedOut.lifeLog.phase == .idle)
        #expect(signedOut.recordingControls == .start)
        #expect(signedOut.speech.preferences.translation.source == "de-DE")
        await runtime.restoreSpeech()
        #expect(await runtime.state.speech.preferences == signedOut.speech.preferences)
        try await g.receive(13, Message(type: 161).encoded)
        #expect(await runtime.state.lifeLog.phase == .idle)
        #expect(await runtime.state.lifeLog.issue?.contains("Sign in") == true)
    }

    @Test func losingTheCloudSessionRevokesOnlyCloudFeaturesWhileConnected() async throws {
        defer { removePreferences() }
        let cloud = RayNeoCloud(client: CloudTests().credentials) { request in
            switch request.url?.path {
            case "/route/account":
                return Data(#"{"data":{"domain":"https://xr-api-eu-p.rayneo.com"}}"#.utf8)
            case "/identify/login":
                return Data(
                    #"{"data":{"accountId":123,"token":"a","refreshToken":"r","expiresIn":5,"rtExpiresIn":3600}}"#
                        .utf8)
            case "/authapi/token/refresh":
                throw CloudError.signInRequired
            default: throw URLError(.badURL)
            }
        }
        try await cloud.login(email: "owner@example.net", password: "fixture")
        let settings = try #require(UserDefaults(suiteName: suite))
        let runtime = GlassesRuntime(voice: .live(cloud), cloud: cloud, defaults: settings)
        let g = ConnectedGlasses(runtime: runtime)
        try await g.connect()
        try await RecordingRuntimeTests().reportRecorder(to: g)
        await runtime.configureSpeechFixture(history: .temporaryDirectory)
        await runtime.refreshVoiceLanguages()
        let signedOut = await runtime.state
        #expect(signedOut.account.email == nil)
        #expect(await runtime.speechCapabilities.isEmpty)
        #expect(signedOut.translationControls(captionsOnly: true).blocker != nil)
        #expect(signedOut.recordingControls == .start)
        #expect(signedOut.account.voiceOverride == "ja-JP")
        #expect(signedOut.connection.ready)
        #expect(signedOut.issue == CloudError.signInRequired.localizedDescription)
    }

    @Test func loggingOutDuringSharedInputClosesBothFeedsAndRejectsLateResults() async throws {
        let f = SpeechRuntimeTests()
        defer {
            removePreferences()
            try? FileManager.default.removeItem(at: f.folder)
        }
        let runtime = try makeRuntime(service: f.service)
        let glasses = ConnectedGlasses(runtime: runtime)
        try await glasses.connect()
        await runtime.configureSpeechFixture(history: f.folder)
        try await glasses.receive(
            6, CapabilityPacket.response("OK", ["small.aisubtitle.segment": "1.4.0.1"]).encoded())
        try await glasses.receive(15, f.settings.encoded)
        try await glasses.receive(19, f.start.encoded)
        let translator = try await f.service.call(0)
        await translator.emit(.ready)
        try await glasses.receive(13, f.wake.encoded)
        let assistant = try await f.service.call(1)
        await assistant.emit(.ready)
        try await glasses.receive(19, f.sample(1))
        try await runtime.logout()
        #expect(!translator.feed.isOpen && !assistant.feed.isOpen)
        await translator.emit(.caption(.init(round: "1", original: "late", translation: "tard", final: true)))
        #expect(await runtime.state.speech.translation == nil)
        #expect(await runtime.state.speech.assistant == nil)
        #expect(try await runtime.conversations().isEmpty)
        #expect(await runtime.state.connection.ready)
    }

    @Test func switchingGlassesKeepsLanguageSettingsAndWaitsForANewRequest() async throws {
        defer { removePreferences() }
        let runtime = try makeRuntime()
        let g = ConnectedGlasses(runtime: runtime)
        try await g.connect()
        await runtime.configureSpeechFixture(history: .temporaryDirectory)
        var choices = SpeechPreferences()
        choices.translation = CaptionSettings(source: "de-DE", target: "fr-FR")
        await runtime.updateSpeech(\.translation, to: choices.translation)
        let next = try makeRuntime()
        let replacement = ConnectedGlasses(runtime: next)
        try await replacement.connect()
        await next.restoreSpeech()
        #expect(await next.state.speech.preferences == choices)
        #expect(await next.speechCapabilities.isEmpty)
        await next.configureSpeechFixture(history: .temporaryDirectory)
        try await replacement.receive(15, SpeechRuntimeTests().settings.encoded)
        #expect(await next.state.lifeLog.phase == .idle)
        await next.selectVoice(nil)
        try await replacement.receive(13, Message(type: 161).encoded)
        #expect(await next.state.lifeLog.issue?.contains("voice language") == true)
        await next.selectVoice("ja-JP")
        #expect(await next.state.lifeLog.phase == .idle)
        try await replacement.receive(13, Message(type: 161).encoded)
        #expect(await next.state.lifeLog.phase == .connecting)
        await next.stopLifeLog()
    }
}

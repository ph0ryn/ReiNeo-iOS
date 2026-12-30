import Foundation
import Testing

@testable import ReiNeoKit

struct AudioPermissionTests {
    private let suite = "ReiNeoTests." + UUID().uuidString

    private func makeRuntime(service: SpeechService = SpeechService()) throws -> GlassesRuntime {
        let cloud = RayNeoCloud(client: CloudTests().credentials) { _ in throw CloudError.cancelled }
        let settings = try #require(UserDefaults(suiteName: suite))
        return GlassesRuntime(voice: service.client, cloud: cloud, defaults: settings)
    }

    private func removePreferences() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    @Test func languageSettingsCanChangeOfflineWithoutStartingAudio() async throws {
        defer { removePreferences() }
        let runtime = try makeRuntime()
        #expect(await runtime.speechCapabilities.isEmpty)
        #expect(await runtime.state.recordingControls.blocker != nil)
        var choices = SpeechPreferences()
        choices.translation = CaptionSettings(source: "de-DE", target: "it-IT")
        await runtime.updateSpeech(choices)
        let restored = try makeRuntime()
        await restored.restoreSpeech()
        #expect(await restored.state.speech.preferences == choices)
        #expect(await restored.state.speech.translation == nil)
        #expect(await restored.state.speech.assistant == nil)
        #expect(await restored.speechCapabilities.isEmpty)
    }

    @Test func signingOutStopsCloudAudioAndKeepsLocalRecordingAndLanguageChoices() async throws {
        defer { removePreferences() }
        let runtime = try makeRuntime()
        let g = ConnectedGlasses(runtime: runtime)
        try await g.connect()
        await runtime.configureSpeechFixture(history: .temporaryDirectory)
        try await RecordingRuntimeTests().reportRecorder(to: g)
        var choices = SpeechPreferences()
        choices.translation = CaptionSettings(source: "de-DE", target: "fr-FR")
        await runtime.updateSpeech(choices)
        await runtime.allowLifeLog(true)
        #expect(await runtime.state.lifeLog.permitted)
        #expect(await runtime.speechCapabilities["app.aisubtitle.segment"] != nil)
        #expect(await runtime.speechCapabilities["app.conversationassist.main"] != nil)
        try await runtime.logout()
        let signedOut = await runtime.state
        #expect(signedOut.account.email == nil)
        #expect(await runtime.speechCapabilities.isEmpty)
        #expect(signedOut.translationControls(captionsOnly: false).blocker != nil)
        #expect(signedOut.answerControls.blocker != nil)
        #expect(!signedOut.lifeLog.permitted)
        #expect(signedOut.recordingControls == .start)
        #expect(signedOut.speech.preferences.translation.source == "de-DE")
        await runtime.restoreSpeech()
        #expect(await runtime.state.speech.preferences == signedOut.speech.preferences)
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

    @Test func onlyLifeLogAuthorizationIsSpecificToTheRegisteredGlasses() async throws {
        defer { removePreferences() }
        let runtime = try makeRuntime()
        let g = ConnectedGlasses(runtime: runtime)
        try await g.connect()
        await runtime.configureSpeechFixture(history: .temporaryDirectory)
        var choices = SpeechPreferences()
        choices.translation = CaptionSettings(source: "de-DE", target: "fr-FR")
        await runtime.updateSpeech(choices)
        await runtime.allowLifeLog(true)
        for same in [true, false] {
            let next = try makeRuntime()
            let saved = Registration(
                id: same ? g.peer.id : UUID(), name: g.peer.name, address: Data(count: 6), client: Data(count: 6),
                confirmed: true)
            await next.restore(saved)
            await next.restoreSpeech()
            let restored = await next.state
            #expect(restored.lifeLog.permitted == same)
            #expect(restored.speech.preferences == choices)
            #expect(await next.speechCapabilities.isEmpty)
        }
    }
}

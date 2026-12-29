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

    private func grant(_ runtime: GlassesRuntime) async {
        var choices = SpeechPreferences()
        choices.allowAssistant = true
        choices.allowTranslation = true
        choices.allowCaptions = true
        choices.translation = CaptionSettings(source: "de-DE", target: "fr-FR")
        await runtime.updateSpeech(choices)
        await runtime.allowRecordingFromGlasses(true)
    }

    @Test func offlineSettingsCanChangeButCannotPreauthorizeAnotherPairOrAccount() async throws {
        defer { removePreferences() }
        let runtime = try makeRuntime()
        await grant(runtime)
        let denied = await runtime.state
        #expect(!denied.speech.preferences.allowAssistant)
        #expect(!denied.speech.preferences.allowTranslation)
        #expect(!denied.speech.preferences.allowCaptions)
        #expect(!denied.recording.allowFromGlasses)
        var choices = SpeechPreferences()
        choices.translation = CaptionSettings(source: "de-DE", target: "it-IT")
        await runtime.updateSpeech(choices)
        let restored = try makeRuntime()
        await restored.restoreSpeech()
        #expect(await restored.state.speech.preferences == choices)
    }

    @Test func signingOutRevokesCloudAudioAndKeepsLocalRecordingAndLanguageChoices() async throws {
        defer { removePreferences() }
        let runtime = try makeRuntime()
        let g = ConnectedGlasses(runtime: runtime)
        try await g.connect()
        await runtime.configureSpeechFixture(history: .temporaryDirectory, allow: false)
        await grant(runtime)
        await runtime.allowLifeLog(true)
        await runtime.allowAnswers(true)
        let allowed = await runtime.state
        #expect(allowed.speech.preferences.allowCaptions && allowed.speech.preferences.allowAssistant)
        #expect(allowed.answers.permitted && allowed.lifeLog.permitted)
        try await runtime.logout()
        let signedOut = await runtime.state
        #expect(signedOut.account.email == nil)
        #expect(!signedOut.speech.preferences.allowAssistant)
        #expect(!signedOut.speech.preferences.allowCaptions)
        #expect(!signedOut.speech.preferences.allowTranslation)
        #expect(!signedOut.lifeLog.permitted && !signedOut.answers.permitted)
        #expect(signedOut.recording.allowFromGlasses)
        #expect(signedOut.speech.preferences.translation.source == "de-DE")
        await runtime.restoreSpeech()
        #expect(await runtime.state.speech.preferences == signedOut.speech.preferences)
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
        await runtime.configureSpeechFixture(history: f.folder, allow: false)
        try await glasses.receive(
            6, CapabilityPacket.response("OK", ["small.aisubtitle.segment": "1.4.0.1"]).encoded())
        try await glasses.receive(15, f.settings.encoded)
        await grant(runtime)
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

    @Test func grantsAreNotInheritedByADifferentPairOfGlasses() async throws {
        defer { removePreferences() }
        let runtime = try makeRuntime()
        let g = ConnectedGlasses(runtime: runtime)
        try await g.connect()
        await runtime.configureSpeechFixture(history: .temporaryDirectory, allow: false)
        await grant(runtime)
        let allowed = await runtime.state
        #expect(allowed.recording.allowFromGlasses && allowed.speech.preferences.allowTranslation)
        for same in [true, false] {
            let next = try makeRuntime()
            let saved = Registration(
                id: same ? g.peer.id : UUID(), name: g.peer.name, address: Data(count: 6), client: Data(count: 6),
                confirmed: true)
            await next.restore(saved)
            await next.restoreSpeech()
            await next.restoreRecordingPreferences()
            let restored = await next.state
            #expect(restored.recording.allowFromGlasses == same)
            #expect(restored.speech.preferences.allowTranslation == same)
            #expect(restored.speech.preferences.allowAssistant == same)
            #expect(restored.speech.preferences.allowCaptions == same)
            #expect(restored.speech.preferences.translation.target == "fr-FR")
        }
    }
}

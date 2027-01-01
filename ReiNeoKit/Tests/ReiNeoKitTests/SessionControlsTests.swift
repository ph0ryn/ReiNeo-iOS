import Foundation
import Testing

@testable import ReiNeoKit

@Suite(.timeLimit(.minutes(1)))
struct SessionControlsTests {
    @Test func signInPromptsNameTheSelectedSpeechApp() {
        let state = GlassesState()
        #expect(state.translationControls(captionsOnly: false) == .blocked("Sign in to RayNeo to use Translation."))
        #expect(state.translationControls(captionsOnly: true) == .blocked("Sign in to RayNeo to use Live Captions."))
    }

    @Test(arguments: [false, true])
    func onlyTheActiveModeOffersControlsWhenStartingFromGlasses(captionsOnly: Bool) async throws {
        let fixture = SpeechRuntimeTests()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let g = try await fixture.setup()
        let business = captionsOnly ? "transcription" : "translation"
        let start = try Message(type: 1, object: ["sid": "live", "trigger": 2, "business": business])
        #expect(await g.runtime.state.translationControls(captionsOnly: captionsOnly) == .start)
        try await g.receive(19, start.encoded)
        let service = try await fixture.service.call(0)
        await service.emit(.ready)
        let live = await g.runtime.state
        #expect(live.translationControls(captionsOnly: captionsOnly) == .pauseAndEnd)
        let reason = captionsOnly ? "End Live Captions to start Translation." : "End Translation to start Live Captions."
        #expect(live.translationControls(captionsOnly: !captionsOnly) == .busy(reason))
        try await g.receive(19, CaptionWire.control("live", reason: 8).encoded)
        #expect(await g.runtime.state.translationControls(captionsOnly: captionsOnly) == .resumeAndEnd)
        try await g.receive(19, CaptionWire.control("live", reason: 9).encoded)
        try await fixture.service.call(1).emit(.ready)
        #expect(await g.runtime.state.translationControls(captionsOnly: captionsOnly) == .pauseAndEnd)
        try await g.receive(19, CaptionWire.control("live", reason: 1).encoded)
        #expect(await g.runtime.state.translationControls(captionsOnly: captionsOnly) == .start)
    }

    @Test func signedInModesAreReadyUntilOneStarts() async throws {
        let fixture = SpeechRuntimeTests()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let g = try await fixture.setup()
        let idle = await g.runtime.state
        #expect(idle.translationControls(captionsOnly: true) == .start)
        #expect(idle.translationControls(captionsOnly: false) == .start)
        #expect(idle.answerControls.blocker != nil)
        #expect(idle.recordingControls.blocker != nil)

        await g.runtime.startTranslation()
        let pending = await g.runtime.state
        #expect(pending.translationControls(captionsOnly: false) == .endOnly)
        #expect(pending.translationControls(captionsOnly: true).blocker != nil)
        #expect(await fixture.service.calls.isEmpty)
        await g.runtime.stopTranslation()
        #expect(await g.runtime.state.translationControls(captionsOnly: false) == .start)
        await g.runtime.handle(.closed(g.id, "Disconnected"))
        let offline = await g.runtime.state
        for controls in [
            offline.translationControls(captionsOnly: false), offline.translationControls(captionsOnly: true),
            offline.answerControls, offline.recordingControls, offline.scriptControls(),
        ] {
            #expect(controls == .disconnected)
            #expect(controls.blocker == nil)
        }
    }

    @Test func conversationControlsFollowTheGlassesAndRespectPhonePause() async throws {
        let fixture = SpeechRuntimeTests()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let g = try await fixture.setup()
        try await g.receive(6, CapabilityPacket.response("OK", ["small.conversationassist.main": "1.0.0.1"]).encoded())
        #expect(await g.runtime.state.answerControls == .start)
        try await g.receive(23, Message(type: 1, object: ["sid": "chat", "trigger": 2]).encoded)
        #expect(await g.runtime.state.answerControls == .endOnly)
        try await fixture.service.call(0).emit(.ready)
        #expect(await g.runtime.state.answerControls == .pauseAndEnd)
        try await g.receive(23, CaptionWire.control("chat", reason: 12).encoded)
        #expect(await g.runtime.state.answerControls == .resumeAndEnd)
        try await g.receive(23, CaptionWire.control("chat", reason: 13).encoded)
        try await fixture.service.call(1).emit(.ready)
        #expect(await g.runtime.state.answerControls == .pauseAndEnd)
        await g.runtime.pauseAnswers()
        try await g.receive(23, CaptionWire.control("chat", reason: 13).encoded)
        #expect(await g.runtime.state.answerControls == .resumeAndEnd)
        try await g.receive(23, CaptionWire.control("chat", reason: 1).encoded)
        #expect(await g.runtime.state.answerControls == .start)
    }

    @Test func recordingControlsFollowStartsFromEitherDevice() async throws {
        let fixture = RecordingRuntimeTests()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let g = try await fixture.setup()
        #expect(await g.runtime.state.recordingControls == .start)
        try await g.receive(14, fixture.begin.encoded)
        try await fixture.wait(g, for: .recording)
        try #require(await g.runtime.state.recordingControls == .pauseAndEnd)
        try await g.receive(14, fixture.sample.encoded)
        try await g.receive(14, fixture.end.encoded)
        try await fixture.wait(g, for: .idle)
        #expect(await g.runtime.state.recordingControls == .start)
        await g.runtime.startRecording()
        try await fixture.wait(g, for: .starting)
        #expect(await g.runtime.state.recordingControls == .endOnly)
        let request = try #require(await g.runtime.recordingRequestForTest())
        try await g.receive(14, request.message(result: 1).encoded)
        #expect(await g.runtime.state.recordingControls == .pauseAndEnd)
        try await g.receive(14, RecordingWire.Control.mark.message(request.id).encoded)
        #expect(await g.runtime.state.recording.markers == 1)
        try await g.receive(14, RecordingWire.Control.pause.message(request.id).encoded)
        #expect(await g.runtime.state.recordingControls == .resumeAndEnd)
        await g.runtime.resumeRecording()
        #expect(await g.runtime.state.recordingControls == .endOnly)
        try await g.receive(14, RecordingWire.Control.resume.message(request.id, response: true).encoded)
        #expect(await g.runtime.state.recordingControls == .pauseAndEnd)
        await g.runtime.stopRecording()
        #expect(await g.runtime.state.recordingControls == .ending)
        try await g.receive(14, RecordingWire.Control.stop.message(request.id, response: true).encoded)
        try await fixture.wait(g, for: .idle)
        #expect(await g.runtime.state.recordingControls == .start)
    }

    @Test func publishedControlsRespectMicrophoneUseAndAllowConfirmedSwitches() async throws {
        let fixture = RecordingRuntimeTests()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let g = try await fixture.setup()
        let capabilities = ["small.aisubtitle.segment": "1.4.0.1", "small.conversationassist.main": "1.0.0.1"]
        try await g.receive(6, CapabilityPacket.response("OK", capabilities).encoded())
        var updates = await g.runtime.updates().makeAsyncIterator()
        let ready = try #require(await updates.next())
        #expect(ready.recordingControls == .start)
        #expect(ready.translationControls(captionsOnly: false) == .start)
        #expect(ready.answerControls == .start)
        #expect(ready.scriptControls(for: .followSpeech) == .start)

        try await g.receive(14, fixture.begin.encoded)
        try await fixture.wait(g, for: .recording)
        let recording = try #require(await updates.next())
        #expect(recording.recordingControls == .pauseAndEnd)
        #expect(recording.translationControls(captionsOnly: false).blocker != nil)
        #expect(recording.answerControls.blocker != nil)
        #expect(recording.scriptControls() == .start)
        #expect(recording.scriptControls(for: .automatic) == .start)
        #expect(recording.scriptControls(for: .followSpeech).blocker != nil)
        try await g.receive(14, fixture.end.encoded)
        try await fixture.wait(g, for: .idle)

        try await g.receive(19, fixture.speech.start.encoded)
        try await fixture.speech.service.call(0).emit(.ready)
        let translating = try #require(await updates.next())
        #expect(translating.translationControls(captionsOnly: false) == .pauseAndEnd)
        #expect(translating.recordingControls.blocker != nil)
        #expect(translating.answerControls == .start)
        await g.runtime.startAnswers()
        #expect(await g.runtime.state.answers.phase == .confirming)
        await g.runtime.confirmAnswers(false)
        await g.runtime.stopTranslation()
        #expect(await g.runtime.state.recordingControls == .start)
    }

    @Test func teleprompterTracksGlassesPlaybackAndEnd() async throws {
        let fixture = TeleprompterTests()
        let g = ConnectedGlasses()
        try await g.connect()
        #expect(await g.runtime.state.scriptControls() == .start)
        try await fixture.transfer(g)
        #expect(await g.runtime.state.scriptControls() == .pauseAndEnd)
        try await g.receive(20, fixture.playing(2, for: fixture.script).encoded)
        #expect(await g.runtime.state.scriptControls() == .resumeAndEnd)
        try await g.receive(20, fixture.playing(for: fixture.script).encoded)
        #expect(await g.runtime.state.scriptControls() == .pauseAndEnd)
        try await g.receive(20, fixture.idle.encoded)
        #expect(await g.runtime.state.scriptControls() == .start)
    }
}

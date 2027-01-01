import Foundation
import Testing

@testable import ReiNeoKit

struct RewindRuntimeTests {
    private let speech = SpeechRuntimeTests()
    private let wire = RewindTests()
    private func setup(signedIn: Bool = true) async throws -> ConnectedGlasses {
        let g = try await speech.setup(signedIn: signedIn)
        try await g.receive(6, CapabilityPacket.update(["small.recall.main": "1.0.0.0"]).encoded())
        return g
    }

    @Test func waitingForAuthenticationAndSettingsSharesOneRewindDeadline() async throws {
        var g = ConnectedGlasses(runtime: GlassesRuntime(voice: speech.service.client))
        await g.runtime.configureSpeechFixture(history: speech.folder)
        try await g.open()
        let arrival = ContinuousClock.now - .seconds(3)
        g.inputTime = arrival
        try await g.receive(29, wire.packet(0, [1], end: true).encoded)
        g.inputTime = nil
        try await g.authenticate()
        try await g.receive(6, CapabilityPacket.response("OK", ["small.recall.main": "1.0.0.0"]).encoded())
        #expect(await g.runtime.state.rewind.phase == .receiving)
        await g.runtime.drainWakes(now: arrival + .seconds(5))
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.rewind.phase == .idle)
        #expect(try await g.messages(on: 29) == [RewindFailure.timeout.message("r")])
        #expect(await speech.service.calls.isEmpty)
    }

    @Test func assigningRewindWarnsWhenLifeLogIsOffWithoutEnablingIt() async throws {
        let g = try await setup()
        let settings = GlassesSettingsTests().settings
        try await g.receive(15, settings.encoded)
        try await g.receive(15, Message.command(21, "life_log_switch", value: 0).encoded)
        #expect(await g.runtime.state.rewindCrownWarning == nil)
        _ = try await g.messages(on: 15)

        await g.runtime.change(.crownWake(6))
        #expect(await g.runtime.state.rewindCrownWarning != nil)
        try await g.receive(15, settings.encoded)
        let writes = try await g.messages(on: 15).filter { $0.type == 5 }
        let change = try #require(writes.first)
        #expect(try change.object()["cmd"] as? String == "wakeup_config")
        #expect(try change.object().nested("payload")?.nested("data")?.integer("crown_switch") == 6)

        let confirmed = Message(
            type: 4, text: #"{"generalSettings":{"wakeupConfig":{"headupSwitch":1,"headupDegree":20,"crownSwitch":6}}}"#)
        try await g.receive(15, confirmed.encoded)
        #expect(await g.runtime.state.pendingChange == nil)
        #expect(await g.runtime.state.rewindCrownWarning != nil)
        #expect(await g.runtime.state.lifeLog.pending == nil)
        #expect(await speech.service.calls.isEmpty)
        try await g.receive(15, Message.command(21, "life_log_switch", value: 1).encoded)
        #expect(await g.runtime.state.rewindCrownWarning == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailedRewindClearsTheTranscriptAndPublishesADismissibleError() async throws {
        let g = try await setup()
        try await g.receive(29, wire.packet(0, [1], end: true).encoded)
        let job = try #require(await g.completionChanges().began.first)
        let clip = try await speech.service.call(0)
        await clip.emit(.ready)
        await clip.emit(.dictation(round: "1", text: "Hello", final: false))
        var updates = await g.runtime.updates().makeAsyncIterator()
        let active = try #require(await updates.next()?.rewind)
        #expect(active.phase == .transcribing)
        #expect(active.text == "Hello")

        await g.runtime.handle(.completionExpired(job))
        let failed = try #require(await updates.next()?.rewind)
        #expect(failed.phase == .idle)
        #expect(failed.text.isEmpty)
        #expect(failed.issue != nil)
        await g.runtime.dismissRewindIssue()
        #expect(await updates.next()?.rewind == RewindState())
    }

    @Test func previouslyCapturedSlicesRequireSignInAndAreNotSharedWithTheLiveAssistant() async throws {
        let g = try await setup(signedIn: false)
        try await g.receive(29, wire.packet(0, [0], id: "declined").encoded)
        #expect(await g.runtime.state.rewind.phase == .idle)
        #expect(await g.runtime.state.rewind.issue != nil)
        #expect(await speech.service.calls.isEmpty)
        await g.runtime.configureSpeechFixture(history: speech.folder)
        try await g.receive(13, speech.solo.encoded)
        let ai = try await speech.service.call(0)
        await ai.emit(.ready)
        try await g.receive(29, wire.packet(1, [2], end: true).encoded)
        #expect(await speech.service.calls.count == 1)
        try await g.receive(29, wire.packet(0, [1]).encoded)
        let recognition = try await speech.service.call(1)
        #expect(recognition.plan == .rewind(language: "ja-JP", task: "r"))
        await recognition.emit(.ready)
        var samples = recognition.feed.makeAsyncIterator()
        #expect(try await samples.next()?.bytes == Data([1]))
        #expect(try await samples.next()?.bytes == Data([2]))
        #expect(try await samples.next() == nil)
        await recognition.emit(.dictation(round: "1", text: "Morning", final: true))
        #expect(await g.runtime.state.rewind.text == "Morning")
        await recognition.emit(.finished)
        #expect(await g.runtime.state.rewind.phase == .idle)
        #expect(await g.runtime.state.speech.assistant?.phase == .listening)
        try await g.receive(29, wire.packet(0, [1]).encoded)
        #expect(await speech.service.calls.count == 2)
        try await g.receive(13, Message(type: 3, data: Data([55])).encoded)
        var live = ai.feed.makeAsyncIterator()
        #expect(try await live.next()?.bytes == Data([55]))
        await g.runtime.stopAssistant()
    }

    @Test func aNewIDOrExitCancelsAudioAndLateResultsCannotEndTheNextSession() async throws {
        let g = try await setup()
        try await g.receive(29, wire.packet(0, [4], id: "old").encoded)
        let old = try await speech.service.call(0)
        await old.emit(.ready)
        try await g.receive(29, wire.packet(0, [5], id: "next").encoded)
        let next = try await speech.service.call(1)
        #expect(!old.feed.isOpen)
        await next.emit(.ready)
        await old.emit(.dictation(round: "2", text: "old", final: true))
        await old.emit(.finished)
        #expect(await g.runtime.state.rewind.text.isEmpty)
        try await g.receive(29, Message(type: 4, object: ["id": "old", "rc": 1]).encoded)
        #expect(next.feed.isOpen)
        try await g.receive(29, Message(type: 4, object: ["id": "next", "rc": 1]).encoded)
        #expect(!next.feed.isOpen)
        #expect(await g.runtime.state.rewind.phase == .idle)
        try await g.receive(29, wire.packet(0, [6], id: "last").encoded)
        let last = try await speech.service.call(2)
        await g.runtime.handle(.closed(g.id, "offline"))
        #expect(!last.feed.isOpen)
    }

    @Test func rewindTimeCoversTheCompleteClipThroughTheLastReceipt() async throws {
        let g = try await setup()
        try await g.receive(29, wire.packet(1, [2], end: true).encoded)
        #expect(await g.completionChanges().isEmpty)
        try await g.receive(29, wire.packet(0, [1]).encoded)
        let job = try #require(await g.completionChanges().began.first)
        guard case .rewind = job else {
            Issue.record("Expected Live Rewind completion")
            return
        }
        let clip = try await speech.service.call(0)
        await clip.emit(.ready)
        await clip.emit(.dictation(round: "1", text: "Hello", final: true))
        _ = try await g.frames(on: 29)
        await clip.emit(.finished)
        let frames = try await g.frames(on: 29)
        let close = try #require(frames.last)
        #expect(try Message(decoding: close.payload).type == 3)
        await g.runtime.handle(.input(g.id, .bytes(.ble, try #require(close.acknowledgment).encode())))
        #expect(await g.completionChanges() == .init(ended: [job]))
        #expect(await g.runtime.state.rewind.phase == .idle)
    }

    @Test func anExpiredClipCannotClearANewerClip() async throws {
        let g = try await setup()
        try await g.receive(29, wire.packet(0, [1], id: "one", end: true).encoded)
        let old = try #require(await g.completionChanges().began.first)
        try await g.receive(29, wire.packet(0, [2], id: "two", end: true).encoded)
        let changes = await g.completionChanges()
        #expect(changes.ended == [old])
        let new = try #require(changes.began.first)
        await g.runtime.handle(.completionExpired(old))
        #expect(await g.runtime.state.rewind.phase == .connecting)
        await g.runtime.handle(.completionExpired(new))
        #expect(await g.runtime.state.rewind.phase == .idle)
        #expect(await g.runtime.state.rewind.issue != nil)
        #expect(await g.completionChanges().isEmpty)
    }

    @Test func stoppingRewindClosesTheFeedEvenAfterTheLastInputWasQueued() async throws {
        let g = try await setup()
        try await g.receive(29, wire.packet(0, [1], end: true).encoded)
        let last = try await speech.service.call(0)
        let job = try #require(await g.completionChanges().began.first)
        await g.runtime.stopRewind()
        #expect(await g.completionChanges() == .init(ended: [job]))
        var reader = last.feed.makeAsyncIterator()
        #expect(try await reader.next() == nil)
        await last.emit(.ready)
        await last.emit(.dictation(round: "1", text: "stale", final: true))
        #expect(await g.runtime.state.rewind.text.isEmpty)
        #expect(await g.runtime.state.rewind.phase == .idle)
    }

    @Test(.timeLimit(.minutes(1))) func malformedRewindRepliesAreNotNetworkFailures() async throws {
        let g = try await setup()
        try await g.receive(29, wire.packet(0, [1], end: true).encoded)
        let call = try await speech.service.call(0)
        await call.emit(.ready)
        await speech.service.fail(0, with: .badReply)
        for await state in await g.runtime.updates() where state.rewind.phase == .idle {
            #expect(state.rewind.issue == VoiceFailure.badReply.localizedDescription)
            break
        }
        let result = try #require(try await g.messages(on: 29).last)
        #expect(try result.object()["text"] as? String == "Service error")
    }
}

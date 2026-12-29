import Foundation
import Testing

@testable import ReiNeoKit

struct WakeTests {
    private let speech = SpeechRuntimeTests()
    private let support = CapabilityPacket.response("OK", ["small.aisubtitle.segment": "1.4.0.1"])

    private func begin() async throws -> ConnectedGlasses {
        let g = ConnectedGlasses(runtime: GlassesRuntime(voice: speech.service.client))
        await g.runtime.configureSpeechFixture(history: speech.folder)
        try await g.open()
        return g
    }

    @Test func expiredStartsAreNeverReplayedAfterALongSuspension() async throws {
        let g = try await begin()
        try await g.authenticate()
        try await g.receive(19, speech.start.encoded)
        await g.runtime.drainWakes(now: .now.advanced(by: .seconds(12)))
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await speech.service.calls.isEmpty)
    }

    @Test func anUnrelatedCapabilityUpdateIsNotTheFullStartupReport() async throws {
        let g = try await begin()
        try await g.authenticate()
        try await g.receive(19, speech.start.encoded)
        try await g.receive(6, CapabilityPacket.update(["small.recall.main": "1.0.0.0"]).encoded())
        try await g.receive(15, speech.settings.encoded)
        try await g.receive(6, support.encoded())
        #expect(await g.runtime.state.speech.translation?.id == "s")
        await g.runtime.stopTranslation()
    }

    @Test func aRestoredMFiStartWaitsForPeerProofThenSettingsAndCapabilitiesInEitherOrder() async throws {
        let g = try await begin()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        try await g.receive(19, speech.start.encoded, on: .mfi)
        try await g.authenticate()
        #expect(await g.runtime.state.speech.issue == nil)
        #expect(await g.runtime.state.speech.translation == nil)
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.translation == nil)
        try await g.receive(6, support.encoded())
        #expect(await g.runtime.state.speech.translation?.id == "s")
        let call = try await speech.service.call(0)
        await call.emit(.ready)
        #expect(await g.runtime.state.speech.translation?.phase == .live)
        await g.runtime.stopTranslation()
    }

    @Test func earlyStandaloneAssistantDoesNotDependOnTheCapabilityList() async throws {
        let g = try await begin()
        try await g.authenticate()
        try await g.receive(13, speech.solo.encoded)
        #expect(await g.runtime.state.speech.assistant == nil)
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.assistant?.phase == .connecting)
        await g.runtime.stopAssistant()
    }

    @Test func aStopWhileRestoringPreventsAStartEvenIfSettingsArriveLater() async throws {
        let g = try await begin()
        try await g.authenticate()
        try await g.receive(19, speech.start.encoded)
        try await g.receive(13, speech.solo.encoded)
        try await g.receive(19, CaptionWire.control("s", reason: 1).encoded)
        try await g.receive(13, Message(type: 8).encoded)
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await speech.service.calls.isEmpty)
    }

    @Test func lossOfOneLinkDropsOnlyItsPendingStartsAndStaleAudioIsNeverForwarded() async throws {
        let g = try await begin()
        try await g.authenticate()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        try await g.receive(19, speech.start.encoded)
        try await g.receive(19, speech.sample(1))
        try await g.receive(13, speech.solo.encoded, on: .mfi)
        await g.runtime.handle(.accessory(g.id, .disconnected))
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.translation?.phase == .connecting)
        #expect(await g.runtime.state.speech.assistant == nil)
        let run = try await speech.service.call(0)
        await run.emit(.ready)
        try await g.receive(19, speech.sample(2))
        var reader = run.feed.makeAsyncIterator()
        #expect(try await reader.next() == Data([2]))
        await g.runtime.stopTranslation()
    }
}

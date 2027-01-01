import Foundation
import Testing

@testable import ReiNeoKit

extension GlassesRuntime {
    fileprivate var scheduledExpiry: ContinuousClock.Instant? { museVoice?.expiry.end }
    fileprivate func exerciseVoiceDeadline() throws {
        let speech = try #require(museVoice)
        let first = try #require(speech.expiry.end)
        timeMuseVoice(speech, after: .seconds(300))
        #expect(speech.expiresAt == speech.deadline)
        #expect(speech.expiry.end == first)
        checkMuseExpiry(speech.session, now: first)
        #expect(speech.expiry.end == speech.deadline)
        timeMuseVoice(speech, after: .seconds(5))
        #expect(speech.expiry.end == speech.expiresAt)
        #expect(speech.expiresAt < first)
        checkMuseExpiry(speech.session, now: speech.expiresAt)
        #expect(speech.expiry.end == nil)
    }

    fileprivate var activeInput: AudioFeature? { audio?.owner?.feature }
}

@Suite(.timeLimit(.minutes(1)))
struct MuseSpeechTests {
    let setup = MuseRuntimeTests()
    let cloud = SpeechService()
    let microphone = Message(
        type: 4, text: #"{"generalSettings":{"productModel":"RayNeo iO","privacyConfig":{"mic_switch":1}}}"#)

    func paired() async throws -> ConnectedGlasses {
        let g = try await setup.setup(service: cloud)
        await g.runtime.configureSpeechFixture(history: URL.temporaryDirectory)
        try await g.receive(15, microphone.encoded)
        return g
    }

    func sample(_ index: UInt32, turn: UInt32 = 42) -> Muse {
        .voice(turn, index, flag: index == 0 ? 1 : 0, audio: Data(repeating: UInt8(index), count: 240))
    }
    func end(_ total: UInt32, turn: UInt32 = 42) -> Muse {
        .voice(turn, total, flag: 2, audio: Data())
    }

    @Test func packetsExtendTheTurnWithoutReplacingTheScheduledCheck() async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        try await g.muse(sample(0))
        let voice = try await cloud.call(0)
        await voice.emit(.ready)
        let scheduled = try #require(await g.runtime.scheduledExpiry)
        for index: UInt32 in 1...17 { try await g.muse(sample(index)) }
        #expect(await g.runtime.scheduledExpiry == scheduled)
        await g.runtime.stopMuseVoice()
        #expect(await g.runtime.scheduledExpiry == nil)
    }

    @Test func extendedCheckHonorsTheTotalLimitAndAShorterTimeout() async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        try await g.muse(sample(0))
        try await g.runtime.exerciseVoiceDeadline()
        #expect(await g.runtime.state.muse.voice == .idle)
        #expect(await g.runtime.state.muse.voiceIssue == "Voice recognition timed out.")
    }

    @Test func relayWorksWithoutSignInButVoiceRequiresAnAccount() async throws {
        defer { setup.cleanup() }
        let g = try await setup.setup(service: cloud)
        try await g.receive(15, microphone.encoded)
        #expect(await g.runtime.state.muse.ready)
        try await g.muse(sample(0))
        try await g.muse(end(1))
        #expect(try await g.outgoingMuse().map(\.packet) == [.voiceText(42, 5, part: 0, count: 1, text: "")])
        #expect(await cloud.calls.isEmpty)
        #expect(await g.runtime.activeInput == nil)
    }

    @Test func streamingReturnsFinalTextAndReleasesTheMicWhileWaitingForTheTail() async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        try await g.muse(sample(0))
        let voice = try await cloud.call(0)
        #expect(voice.plan == .recognition("ja-JP"))
        await voice.emit(.ready)
        try await g.muse(sample(0))
        try await g.muse(sample(2))
        try await g.muse(sample(1))
        try await g.muse(end(3))
        #expect(await g.runtime.activeInput == nil)
        var incoming = voice.feed.makeAsyncIterator()
        for index: UInt8 in 0...2 {
            #expect(try await incoming.next()?.bytes == Data(repeating: index, count: 240))
        }
        #expect(voice.feed.isOpen)
        #expect(await g.runtime.state.muse.voice == .transcribing)
        await voice.emit(.transcript("今日", final: false))
        #expect(try await g.outgoingMuse().isEmpty)
        await voice.emit(.transcript("今日は", final: true))
        let result = try await g.outgoingMuse(waitFor: 1)
        #expect(result.map(\.packet) == [.voiceText(42, 0, part: 0, count: 1, text: "今日は")])
        #expect(!voice.feed.isOpen)
        #expect(await g.runtime.state.muse.voice == .idle)
    }

    @Test func newInterimTextCancelsPendingFinalization() async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        try await g.muse(sample(0))
        let voice = try await cloud.call(0)
        await voice.emit(.ready)
        try await g.muse(end(1))
        await voice.emit(.transcript("Good", final: true))
        await voice.emit(.transcript(" morning", final: false))
        try await Task.sleep(for: .milliseconds(600))
        #expect(await g.runtime.state.muse.voice == .transcribing)
        #expect(try await g.outgoingMuse().isEmpty)
        await voice.emit(.transcript(" morning", final: true))
        let result = try await g.outgoingMuse(waitFor: 1)
        #expect(result.map(\.packet) == [.voiceText(42, 0, part: 0, count: 1, text: "Good morning")])
    }

    @Test(arguments: [true, false])
    func onlyCompleteMuseAudioRequestsTimeAndExpirationLeavesChatConnected(expire: Bool) async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        try await g.muse(sample(0))
        let voice = try await cloud.call(0)
        await voice.emit(.ready)
        #expect(await g.completionChanges().isEmpty)
        try await g.muse(end(1))
        let job = try #require(await g.completionChanges().began.first)
        guard case .muse = job else {
            Issue.record("Expected Muse completion")
            return
        }
        if expire {
            await g.runtime.handle(.completionExpired(job))
            #expect(await g.runtime.state.muse.voiceIssue != nil)
            #expect(await g.completionChanges().isEmpty)
        } else {
            await voice.emit(.transcript("Hi", final: true))
            await voice.emit(.finished)
            #expect(await g.completionChanges() == .init(ended: [job]))
        }
        #expect(!voice.feed.isOpen)
        #expect(await g.runtime.state.muse.voice == .idle)
        #expect(await g.runtime.state.muse.ready)
    }

    @Test func invalidOrCancelledTurnsCannotLeakIntoTheNextUtterance() async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        try await g.muse(sample(0))
        let first = try await cloud.call(0)
        try await g.muse(sample(2))
        try await g.muse(end(3))
        #expect(try await g.outgoingMuse().map(\.packet) == [.voiceText(42, 8, part: 0, count: 1, text: "")])
        #expect(!first.feed.isOpen)
        try await g.muse(sample(0, turn: 44))
        let second = try await cloud.call(1)
        try await g.muse(.voice(42, 1, flag: 4, audio: Data()))
        #expect(second.feed.isOpen)
        await first.emit(.ready)
        await first.emit(.transcript("Discard", final: true))
        try await g.muse(.voice(44, 1, flag: 4, audio: Data()))
        #expect(!second.feed.isOpen)
        #expect(try await g.outgoingMuse().isEmpty)
    }

    @Test func oldBusWaitsForTheFullTurnAndRespondsOnceOnTheOriginalBus() async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        func send(_ packet: Muse, raw: Bool = false) async throws {
            let bytes = try packet.encoded()
            try await g.receive(13, Message(type: 14, data: raw ? Data(bytes.dropFirst(3)) : bytes).encoded)
        }
        try await send(sample(0), raw: true)
        try await send(sample(2))
        try await send(sample(1))
        #expect(await cloud.calls.isEmpty)
        try await send(end(3), raw: true)
        let session = try await cloud.call(0)
        await session.emit(.ready)
        var input = session.feed.makeAsyncIterator()
        for index: UInt8 in 0...2 {
            #expect(try await input.next()?.bytes == Data(repeating: index, count: 240))
        }
        await session.emit(.transcript("…", final: true))
        await session.emit(.finished)
        let response = try await g.messages(on: 13)
        #expect(try response == [Message(type: 15, object: ["text": "…", "final": true])])
        try await send(sample(0))
        try await send(sample(1))
        try await send(sample(1))
        try await send(end(2))
        let failed = try await g.messages(on: 13)
        #expect(try failed == [Message(type: 15, object: ["text": "", "final": true])])
        #expect(await cloud.calls.count == 1)
    }

    @Test func cancelingVoiceDuringAnUtteranceLeavesTheChatOnline() async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        try await g.muse(setup.start)
        _ = try await g.outgoingMuse(waitFor: 1)
        try await g.muse(sample(0))
        let voice = try await cloud.call(0)
        await voice.emit(.ready)
        try await g.muse(end(1))
        await g.runtime.stopMuseVoice()
        #expect(!voice.feed.isOpen)
        #expect(await g.runtime.state.muse.openStreams == 1)
        await voice.emit(.transcript("Private", final: true))
        await voice.emit(.finished)
        #expect(try await g.outgoingMuse().map(\.packet) == [.voiceText(42, 8, part: 0, count: 1, text: "")])
    }

    @Test func onceCaptureEndsAnAssistantCanUseTheMicWithoutTakingOverFinalization() async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        try await g.muse(sample(0))
        let muse = try await cloud.call(0)
        await muse.emit(.ready)
        try await g.muse(end(1))
        try await g.receive(13, Message(type: 1, text: #"{"rc":3}"#).encoded)
        let assistant = try await cloud.call(1)
        await assistant.emit(.ready)
        await muse.emit(.transcript("One", final: true))
        await muse.emit(.finished)
        #expect(try await g.outgoingMuse().map(\.packet) == [.voiceText(42, 0, part: 0, count: 1, text: "One")])
        #expect(assistant.feed.isOpen)
        #expect(await g.runtime.activeInput == .assistant)
        try await g.muse(sample(0, turn: 43))
        try await g.muse(end(1, turn: 43))
        #expect(try await g.outgoingMuse().map(\.packet) == [.voiceText(43, 8, part: 0, count: 1, text: "")])
        #expect(await cloud.calls.count == 2)
        await g.runtime.stopAssistant()
    }

    @Test func losingSupportForMuseInvalidatesTheActiveLinkWithoutReplayingTheTurn() async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        try await g.muse(sample(0))
        let voice = try await cloud.call(0)
        await voice.emit(.ready)
        try await g.receive(6, CapabilityPacket.response("OK", [:]).encoded())
        #expect(!voice.feed.isOpen)
        #expect(await !g.runtime.state.muse.ready)
        #expect(await g.runtime.activeInput == nil)
        try await g.receive(6, CapabilityPacket.response("OK", setup.caps).encoded())
        try await g.muse(.ready(true))
        await voice.emit(.transcript("Discard", final: true))
        _ = try await g.outgoingMuse()
        #expect(await g.runtime.state.muse.ready)
        #expect(await g.runtime.state.muse.voice == .idle)
    }

    @Test func disconnectAndAccountRevocationAlsoCancelDetachedSpeech() async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.muse(sample(0), on: .mfi)
        let first = try await cloud.call(0)
        try await g.muse(end(1), on: .mfi)
        await g.runtime.handle(.accessory(g.id, .disconnected))
        #expect(!first.feed.isOpen)
        try await g.muse(sample(0, turn: 49))
        let second = try await cloud.call(1)
        await second.emit(.ready)
        try await g.muse(end(1, turn: 49))
        try await g.runtime.logout()
        #expect(!second.feed.isOpen)
        #expect(await g.runtime.state.muse.ready)
        try await g.muse(sample(0, turn: 50))
        #expect(await g.runtime.state.muse.voice == .idle)
        #expect(await cloud.calls.count == 2)
        let other = try ConnectedGlasses(runtime: setup.runtime(), peer: g.peer)
        try await other.connect()
        try await other.receive(6, CapabilityPacket.response("OK", setup.caps).encoded())
        try await other.muse(.ready(true))
        #expect(await other.runtime.state.muse.ready)
        #expect(await other.runtime.state.muse.voice == .idle)
    }

    @Test func malformedServiceReplyIsDistinctFromInvalidMuseAudio() async throws {
        defer { setup.cleanup() }
        let g = try await paired()
        try await g.muse(sample(0))
        let call = try await cloud.call(0)
        await call.emit(.ready)
        try await g.muse(end(1))
        await cloud.fail(0, with: .badReply)
        for await state in await g.runtime.updates() where state.muse.voice == .idle {
            #expect(state.muse.voiceIssue == VoiceFailure.badReply.localizedDescription)
            break
        }
        #expect(try await g.outgoingMuse().map(\.packet) == [.voiceText(42, 5, part: 0, count: 1, text: "")])
    }
}

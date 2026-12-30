import Foundation
import Testing

@testable import ReiNeoKit

actor SpeechService {
    struct Call: Sendable {
        let plan: VoicePlan
        let feed: AudioFeed
        let emit: VoiceReceiver
    }
    var calls: [Call] = []
    var failures: [Int: VoiceFailure] = [:]

    nonisolated var client: VoiceClient {
        VoiceClient { plan, _, feed, event in
            let index = await self.begin(.init(plan: plan, feed: feed, emit: event))
            while !Task.isCancelled {
                if let failure = await self.failures[index] { throw failure }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    func begin(_ item: Call) -> Int {
        calls.append(item)
        return calls.count - 1
    }
    func fail(_ index: Int, with issue: VoiceFailure) { failures[index] = issue }
    func call(_ index: Int) async throws -> Call {
        let until = ContinuousClock.now.advanced(by: .seconds(3))
        while calls.count <= index && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(3)) }
        try #require(calls.count > index)
        return calls[index]
    }
}

extension GlassesRuntime {
    func configureSpeechFixture(history: URL, allow: Bool = true) {
        historyDirectory = history
        state.account.email = "owner@example.net"
        state.account.voiceOverride = "ja-JP"
        state.speech.preferences.allowTranslation = allow
        state.speech.preferences.allowAssistant = allow
    }
}

struct SpeechRuntimeTests {
    let service = SpeechService()
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let sid = "s"
    let wake = Message(type: 1, text: #"{"rc":7,"mode":2}"#)
    let start = Message(type: 1, text: #"{"sid":"s","trigger":2}"#)
    let solo = Message(type: 1, text: #"{"rc":3}"#)
    let settings = Message(
        type: 4, text: #"{"generalSettings":{"productModel":"RayNeo iO","privacyConfig":{"mic_switch":1}}}"#)

    @Test func differentAssistantProvidersAndUnrecognizedModesCannotUseRayNeoAudio() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let g = try await setup()
        try await g.receive(13, Message(type: 1, text: #"{"rc":3,"linkType":1}"#).encoded)
        #expect(await g.runtime.state.speech.assistant == nil)
        try await g.receive(13, Message(type: 1, text: #"{"rc":1}"#).encoded)
        #expect(await g.runtime.state.speech.assistant == nil)
        try await g.receive(13, Message(type: 1, text: #"{"rc":3,"linkType":2}"#).encoded)
        let live = try await service.call(0)
        await live.emit(.ready)
        #expect(await g.runtime.state.speech.assistant?.phase == .listening)
        await g.runtime.stopAssistant()
        try await g.receive(13, Message(type: 1, text: #"{"rc":3,"linkType":3}"#).encoded)
        let current = try await service.call(1)
        await current.emit(.ready)
        #expect(await g.runtime.state.speech.assistant?.phase == .listening)
        await current.emit(.transcript("Two plus three?", final: true))
        await current.emit(.answer("5", final: false))
        #expect(try await g.messages(on: 13).allSatisfy { $0.type != 12 })
        await current.emit(.answer("", final: true))
        let replies = try await g.messages(on: 13)
        #expect(replies.map(\.type) == [32, 12])
        #expect(try replies.last?.object().isEmpty == true)
        #expect(await g.runtime.state.speech.assistant?.answer == "5")
        _ = try await g.runtime.conversations()
        await g.runtime.stopAssistant()
    }

    @Test func sameNumberFromANewCloudStreamDoesNotOverwriteThePreviousTurn() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let g = try await setup()
        try await g.receive(19, start.encoded)
        let first = try await service.call(0)
        await first.emit(.ready)
        await first.emit(.caption(.init(round: "1", original: "Hello", translation: "こんにちは", final: true)))
        await g.runtime.pauseTranslation()
        await g.runtime.resumeTranslation()
        let second = try await service.call(1)
        await second.emit(.ready)
        await second.emit(.caption(.init(round: "1", original: "Goodbye", translation: "さようなら", final: true)))
        #expect(await g.runtime.state.speech.translation?.line?.original == "Goodbye")
        await g.runtime.stopTranslation()
        let saved = try await g.runtime.conversations()
        #expect(saved.first?.entries.map(\.input) == ["Hello", "Goodbye"])
    }

    @Test func endingASharedSourceAlsoEndsAnAssistantOnADifferentLink() async throws {
        let g = try await setup()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(19, start.encoded, on: .mfi)
        let first = try await service.call(0)
        await first.emit(.ready)
        try await g.receive(13, wake.encoded)
        let ai = try await service.call(1)
        await ai.emit(.ready)
        await g.runtime.handle(.accessory(g.id, .disconnected))
        #expect(!ai.feed.isOpen && !first.feed.isOpen)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.connection.ready)
    }

    @Test func rejectedTranslationDoesNotTakeTheMicrophoneAwayFromAQuestion() async throws {
        let g = try await setup()
        try await g.receive(19, start.encoded)
        let first = try await service.call(0)
        await first.emit(.ready)
        try await g.receive(13, wake.encoded)
        let ai = try await service.call(1)
        await ai.emit(.ready)
        await service.fail(0, with: .rejected)
        let until = ContinuousClock.now.advanced(by: .seconds(1))
        while first.feed.isOpen && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!first.feed.isOpen && ai.feed.isOpen)
        try await g.receive(19, sample(7))
        var listener = ai.feed.makeAsyncIterator()
        #expect(try await listener.next() == Data([7]))
        await g.runtime.stopAssistant()
        #expect(await g.runtime.state.speech.translation == nil)
    }

    func setup(allow: Bool = true) async throws -> ConnectedGlasses {
        let glasses = ConnectedGlasses(runtime: GlassesRuntime(voice: service.client))
        await glasses.runtime.configureSpeechFixture(history: folder, allow: allow)
        try await glasses.connect()
        try await glasses.receive(
            6, CapabilityPacket.response("OK", ["small.aisubtitle.segment": "1.4.0.1"]).encoded())
        try await glasses.receive(15, settings.encoded)
        return glasses
    }

    func sample(_ number: Int) throws -> Data {
        try Message(
            type: 14, object: ["sid": sid, "stream_revision": 1, "seq": number], data: Data([UInt8(number)])
        ).encoded
    }

    @Test func backgroundSharedQuestionOnlyGetsLiveFramesAndDoesNotBreakTheTranslationHistory() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let g = try await setup()
        let runtime = g.runtime
        try await g.receive(19, start.encoded)
        let captions = try await service.call(0)
        #expect(captions.plan == .translation(CaptionSettings()))
        #expect(await runtime.state.speech.translation?.phase == .connecting)
        await captions.emit(.ready)
        await runtime.setForeground(true)
        await runtime.setForeground(false)
        try await g.receive(19, sample(1))
        try await g.receive(13, wake.encoded)
        try await g.receive(13, wake.encoded)
        let ai = try await service.call(1)
        #expect(ai.plan == .assistant("ja-JP"))
        await ai.emit(.ready)
        #expect(await runtime.state.speech.assistant?.shared == true)
        #expect(await runtime.state.speech.translation?.phase == .live)
        try await g.receive(19, sample(2))
        try await g.receive(19, sample(2))
        try await g.receive(13, Message(type: 3, data: Data([55])).encoded)
        var ask = ai.feed.makeAsyncIterator()
        #expect(try await ask.next() == Data([2]))
        await ai.emit(.transcript("Miles?", final: true))
        #expect(!ai.feed.isOpen)
        #expect(await runtime.state.speech.assistant?.phase == .thinking)
        try await g.receive(19, sample(3))
        await ai.emit(.answer("Kilometers.", final: true))
        await ai.emit(.finished)
        var transcript = captions.feed.makeAsyncIterator()
        for n: UInt8 in 1...3 { #expect(try await transcript.next() == Data([n])) }
        for n in 1...2 {
            let line = CaptionLine(round: String(n), original: "Hi", translation: "はい", final: true)
            await captions.emit(.caption(line))
            await captions.emit(.caption(line))
        }
        try await g.receive(13, Message(type: 8).encoded)
        #expect(captions.feed.isOpen)
        #expect(await service.calls.count == 2)
        try await g.receive(19, CaptionWire.control(sid, reason: 1).encoded)
        #expect(!captions.feed.isOpen)
        let saved = try await runtime.conversations()
        #expect(saved.count == 2)
        #expect(saved.first(where: { $0.kind == .translation })?.entries.count == 2)
        #expect(saved.first(where: { $0.kind == .assistant })?.entries.first?.input == "Miles?")
        #expect(await runtime.state.speech.translation == nil)
        #expect(await runtime.state.speech.assistant == nil)
    }

    @Test func pauseAndDisconnectRevokeFeedsAndLateRepliesCannotChangeLaterSessions() async throws {
        let g = try await setup()
        try await g.receive(19, start.encoded)
        let first = try await service.call(0)
        await first.emit(.ready)
        try await g.receive(13, wake.encoded)
        let ai = try await service.call(1)
        await ai.emit(.ready)
        await g.runtime.pauseTranslation()
        #expect(!first.feed.isOpen && !ai.feed.isOpen)
        #expect(await g.runtime.state.speech.translation?.phase == .paused)
        try await g.receive(19, CaptionWire.control(sid, reason: 13).encoded)
        #expect(await g.runtime.state.speech.translation?.phase == .paused)
        await g.runtime.resumeTranslation()
        let next = try await service.call(2)
        await next.emit(.ready)
        await first.emit(.caption(.init(round: "old", original: "late", translation: "", final: false)))
        #expect(await g.runtime.state.speech.translation?.line == nil)
        #expect(await g.runtime.state.speech.translation?.phase == .live)
        try await g.receive(13, wake.encoded)
        let secondAI = try await service.call(3)
        await g.runtime.handle(.closed(g.id, "Test"))
        #expect(!next.feed.isOpen && !secondAI.feed.isOpen)
        await secondAI.emit(.ready)
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.speech.translation == nil)
    }

    @Test func aFoldedOrStaleStartResultCannotTakeOverAnActiveAssistant() async throws {
        let g = try await setup()
        try await g.receive(13, solo.encoded)
        let ai = try await service.call(0)
        await ai.emit(.ready)
        await g.runtime.startTranslation()
        let first = try #require(await g.runtime.state.speech.translation?.id)
        try await g.receive(19, CaptionWire.startResponse("stale", code: 1, settings: .init()).encoded)
        #expect(await g.runtime.state.speech.translation?.phase == .waitingForGlasses)
        try await g.receive(19, CaptionWire.startResponse(first, code: 11, settings: .init()).encoded)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await g.runtime.state.speech.issue?.contains("temples") == true)
        #expect(ai.feed.isOpen)
        await g.runtime.startTranslation()
        let second = try #require(await g.runtime.state.speech.translation?.id)
        try await g.receive(19, CaptionWire.startResponse(second, code: 1, settings: .init()).encoded)
        let live = try await service.call(1)
        #expect(!ai.feed.isOpen && live.feed.isOpen)
        try await g.receive(13, solo.encoded)
        #expect(await g.runtime.state.speech.assistant == nil)
        await g.runtime.stopTranslation()
    }

    @Test func noOptInOrSourceMeansNoVoiceConnectionAndMicRevocationEndsBothSessions() async throws {
        let g = try await setup(allow: false)
        try await g.receive(19, start.encoded)
        try await g.receive(13, solo.encoded)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await g.runtime.state.speech.assistant == nil)
        await g.runtime.configureSpeechFixture(history: folder)
        try await g.receive(13, wake.encoded)
        #expect(await g.runtime.state.speech.assistant == nil)
        try await g.receive(19, start.encoded)
        let primary = try await service.call(0)
        try await g.receive(13, wake.encoded)
        let shared = try await service.call(1)
        try await g.receive(
            15,
            Message(
                type: 4, text: #"{"generalSettings":{"productModel":"RayNeo iO","privacyConfig":{"mic_switch":0}}}"#
            ).encoded)
        #expect(!primary.feed.isOpen && !shared.feed.isOpen)
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.speech.translation == nil)
    }

    @Test func failedCaptionConnectionRetriesIndependentlyOfSharedAudio() async throws {
        let g = try await setup()
        try await g.receive(19, start.encoded)
        let first = try await service.call(0)
        await first.emit(.ready)
        try await g.receive(13, wake.encoded)
        let ai = try await service.call(1)
        await ai.emit(.ready)
        await service.fail(0, with: .disconnected)
        let renewed = try await service.call(2)
        #expect(await g.runtime.state.speech.translation?.phase == .reconnecting)
        #expect(ai.feed.isOpen && !first.feed.isOpen)
        await renewed.emit(.ready)
        #expect(await g.runtime.state.speech.translation?.phase == .live)
        try await g.receive(19, sample(4))
        var ask = ai.feed.makeAsyncIterator()
        #expect(try await ask.next() == Data([4]))
        await g.runtime.stopTranslation()
        #expect(!ai.feed.isOpen && !renewed.feed.isOpen)
    }
}

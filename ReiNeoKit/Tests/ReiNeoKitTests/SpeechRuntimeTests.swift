import Foundation
import Testing

@testable import ReiNeoKit

actor SpeechService {
    struct Call: Sendable {
        let plan: VoicePlan
        let retryGroup: UUID?
        let feed: AudioFeed
        let emit: VoiceReceiver

        func publishes(_ event: VoiceEvent, in runtime: GlassesRuntime) async -> Bool {
            let updates = await runtime.updates()
            return await Task {
                var iterator = updates.makeAsyncIterator()
                _ = await iterator.next()
                await emit(event)
                // A buffered update is delivered immediately. Cancel so an empty stream cannot suspend.
                withUnsafeCurrentTask { $0?.cancel() }
                return await iterator.next() != nil
            }.value
        }
    }
    var calls: [Call] = []
    var failures: [Int: Error] = [:]

    nonisolated var client: VoiceClient {
        VoiceClient { plan, _, feed, retryGroup, _, event in
            let index = await self.begin(.init(plan: plan, retryGroup: retryGroup, feed: feed, emit: event))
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
    func fail(_ index: Int, error: Error) { failures[index] = error }
    func fail(_ index: Int, with issue: VoiceFailure) { failures[index] = issue }
    func call(_ index: Int) async throws -> Call {
        let until = ContinuousClock.now.advanced(by: .seconds(3))
        while calls.count <= index && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(3)) }
        try #require(calls.count > index)
        return calls[index]
    }
}

extension GlassesRuntime {
    func configureSpeechFixture(history: URL) {
        historyDirectory = history
        state.account.email = "owner@example.net"
        state.account.voiceOverride = "ja-JP"
    }

    func advanceDeliveryTimeout() {
        _ = device?.expireRequests(at: .now.advanced(by: .seconds(6)))
    }

    func fillDeliveryWindow() throws {
        let device = try #require(device)
        while device.delivery.pending < 32767 {
            _ = try device.packet(bus: 13, payload: Data())
        }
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

    @Test(arguments: [Link.ble, .mfi])
    func disconnectingAStalledTranslationDoesNotSendAStopOverTheLostLink(_ link: Link) async throws {
        let g = try await setup()
        if link == .mfi { await g.runtime.handle(.accessory(g.id, .connected("test"))) }
        try await g.receive(19, start.encoded, on: link)
        let translation = try await service.call(0)
        await translation.emit(.ready)
        try await g.receive(13, wake.encoded, on: link)
        let assistant = try await service.call(1)
        await assistant.emit(.ready)
        await service.fail(0, with: .rejected)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while translation.feed.isOpen, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await g.runtime.state.speech.translation?.phase == .unavailable)
        _ = try await g.frames(on: 19, link: link)
        if link == .mfi {
            await g.runtime.handle(.accessory(g.id, .disconnected))
        } else {
            await g.runtime.handle(.closed(g.id, "Disconnected"))
        }
        #expect(try await g.frames(on: 19, link: link).isEmpty)
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(!assistant.feed.isOpen)
        #expect(await g.runtime.state.connection.ready == (link == .mfi))
    }

    @Test func losingOnlyTheAssistantLinkFinishesAStalledTranslationOnTheSurvivingLink() async throws {
        let g = try await setup()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(19, start.encoded)
        let translation = try await service.call(0)
        await translation.emit(.ready)
        try await g.receive(13, wake.encoded, on: .mfi)
        let ai = try await service.call(1)
        await ai.emit(.ready)
        await service.fail(0, with: .rejected)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while translation.feed.isOpen, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await g.runtime.state.speech.translation?.phase == .unavailable)
        _ = try await g.frames(on: 19)
        await g.runtime.handle(.accessory(g.id, .disconnected))
        #expect(try await g.messages(on: 19) == [CaptionWire.control(sid, reason: 7)])
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.connection.ready)
    }

    @Test func endingTheSourceWhileTheAssistantAnswersReleasesBothSessions() async throws {
        let g = try await setup()
        try await g.receive(19, start.encoded)
        let translation = try await service.call(0)
        await translation.emit(.ready)
        try await g.receive(13, wake.encoded)
        let ai = try await service.call(1)
        await ai.emit(.ready)
        await ai.emit(.thinking)
        let pending = try #require(await g.completionChanges().began.first)
        #expect(!ai.feed.isOpen && translation.feed.isOpen)
        await g.runtime.stopTranslation()
        #expect(await g.completionChanges().ended == [pending])
        #expect(!translation.feed.isOpen)
        await ai.emit(.answer("Late answer", final: true))
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.speech.translation == nil)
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
        #expect(try await listener.next()?.bytes == Data([7]))
        await g.runtime.stopAssistant()
        #expect(await g.runtime.state.speech.translation == nil)
    }

    func setup(signedIn: Bool = true, runtime: GlassesRuntime? = nil) async throws -> ConnectedGlasses {
        let glasses = ConnectedGlasses(runtime: runtime ?? GlassesRuntime(voice: service.client))
        if signedIn { await glasses.runtime.configureSpeechFixture(history: folder) }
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

    @Test(arguments: [true, false])
    func backgroundTimeEndsWithTheFinalAcknowledgmentOrItsTimeout(acknowledge: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let g = try await setup()
        try await g.receive(13, solo.encoded)
        let ai = try await service.call(0)
        await ai.emit(.ready)
        #expect(await g.completionChanges().isEmpty)
        await ai.emit(.speechEnded)
        await ai.emit(.transcript("Two plus two?", final: true))
        await ai.emit(.thinking)
        await ai.emit(.answer("Four", final: false))
        let requests = await g.completionChanges()
        try #require(requests.began.count == 1 && requests.ended.isEmpty)
        let round = requests.began[0]
        await ai.emit(.answer(".", final: true))
        let frames = try await g.frames(on: 13)
        let answer = try #require(frames.first)
        let end = try #require(frames.last)
        #expect(try Message(decoding: end.payload).type == 12)
        await g.runtime.handle(.input(g.id, .bytes(.ble, try #require(answer.acknowledgment).encode())))
        #expect(await g.completionChanges().isEmpty)
        if acknowledge {
            await g.runtime.handle(.input(g.id, .bytes(.ble, try #require(end.acknowledgment).encode())))
        } else {
            await g.runtime.advanceDeliveryTimeout()
            try await g.receive(15, settings.encoded)
            #expect(await g.runtime.state.delivery.unconfirmed > 0)
        }
        #expect(await g.completionChanges() == ConnectedGlasses.CompletionChanges(ended: [round]))
        #expect(await g.runtime.state.speech.assistant?.phase == .complete)
        await g.runtime.stopAssistant()
        #expect(await g.completionChanges().isEmpty)
        #expect(try await g.runtime.conversations().first?.entries.first?.output == "Four.")
    }

    @Test func returningToTheForegroundBeforeExpirationStillDeliversTheAnswerOnce() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let g = try await setup()
        try await g.receive(13, solo.encoded)
        let ai = try await service.call(0)
        await ai.emit(.ready)
        await ai.emit(.transcript("Two?", final: true))
        let round = try #require(await g.completionChanges().began.first)
        await g.runtime.setForeground(true)
        await g.runtime.handle(.completionExpired(round))
        await ai.emit(.answer("Two.", final: true))
        let frames = try await g.frames(on: 13)
        let end = try #require(frames.last)
        await g.runtime.handle(.input(g.id, .bytes(.ble, try #require(end.acknowledgment).encode())))
        #expect(await g.completionChanges().isEmpty)
        #expect(await g.runtime.state.speech.assistant?.phase == .complete)
        await g.runtime.stopAssistant()
        #expect(try await g.runtime.conversations().first?.entries.first?.output == "Two.")
    }

    @Test func repeatedSpeechAndResponseSignalsAdvanceEachQuestionOnlyOnce() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let g = try await setup()
        try await g.receive(13, solo.encoded)
        let ai = try await service.call(0)
        await ai.emit(.ready)
        await ai.emit(.speechBegan)
        await ai.emit(.transcript("Ready?", final: false))
        await ai.emit(.speechEnded)
        await ai.emit(.transcript("Ready?", final: true))
        #expect(await !ai.publishes(.thinking, in: g.runtime))
        #expect(await ai.publishes(.responding, in: g.runtime))
        #expect(await !ai.publishes(.responding, in: g.runtime))
        await ai.emit(.answer("Ye", final: false))
        await ai.emit(.answer("s", final: true))
        let output = try await g.messages(on: 13)
        for signal in [(2, 1), (4, 1), (4, 2), (2, 2), (9, 2), (9, 3)] {
            let expected = try AssistantWire.control(UInt32(signal.0), signal.1)
            #expect(output.filter { $0 == expected }.count == 1)
        }
        #expect(await g.runtime.state.speech.assistant?.phase == .complete)
        #expect(await g.runtime.state.speech.assistant?.answer == "Yes")
        try await g.receive(13, Message(type: 11, text: "{}").encoded)
        let next = try await service.call(1)
        await next.emit(.ready)
        await ai.emit(.answer("Old", final: true))
        #expect(await g.runtime.state.speech.assistant?.question == "")
        #expect(await g.runtime.state.speech.assistant?.answer == "")
        #expect(await g.runtime.state.speech.assistant?.phase == .listening)
        await g.runtime.stopAssistant()
        let history = try await g.runtime.conversations()
        #expect(history.first?.entries.map(\.output) == ["Yes"])
    }

    @Test func anExpiredAnswerCannotStopTranslationOrANewQuestion() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let g = try await setup()
        try await g.receive(19, start.encoded)
        let translation = try await service.call(0)
        await translation.emit(.ready)
        try await g.receive(13, wake.encoded)
        let first = try await service.call(1)
        await first.emit(.ready)
        await first.emit(.transcript("One", final: true))
        let oldRound = try #require(await g.completionChanges().began.first)
        await first.emit(.answer("1", final: true))
        try await g.receive(13, Message(type: 11, text: "{}").encoded)
        #expect(await g.completionChanges() == ConnectedGlasses.CompletionChanges(ended: [oldRound]))
        let next = try await service.call(2)
        await next.emit(.ready)
        await next.emit(.thinking)
        let newRound = try #require(await g.completionChanges().began.first)
        #expect(newRound != oldRound)
        await g.runtime.handle(.completionExpired(oldRound))
        #expect(await g.runtime.state.speech.assistant?.phase == .thinking)
        await g.runtime.handle(.completionExpired(newRound))
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.speech.issue != nil)
        #expect(await g.runtime.state.speech.translation?.phase == .live)
        try await g.receive(19, sample(8))
        var feed = translation.feed.makeAsyncIterator()
        #expect(try await feed.next()?.bytes == Data([8]))
        await g.runtime.stopTranslation()
        #expect(try await g.runtime.conversations().first?.entries.first?.output == "1")
    }

    @Test(arguments: [true, false])
    func aCancelledAnswerReleasesBackgroundTime(disconnect: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let g = try await setup()
        try await g.receive(13, solo.encoded)
        let ai = try await service.call(0)
        await ai.emit(.ready)
        await ai.emit(.responding)
        let round = try #require(await g.completionChanges().began.first)
        if disconnect {
            await g.runtime.handle(.closed(g.id, "Disconnected"))
        } else {
            await g.runtime.stopAssistant()
        }
        #expect(await g.completionChanges() == ConnectedGlasses.CompletionChanges(ended: [round]))
        await ai.emit(.answer("Too late", final: true))
        #expect(await g.runtime.state.speech.assistant == nil)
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
        #expect(try await ask.next()?.bytes == Data([2]))
        await ai.emit(.transcript("Miles?", final: true))
        #expect(!ai.feed.isOpen)
        #expect(await runtime.state.speech.assistant?.phase == .thinking)
        try await g.receive(19, sample(3))
        await ai.emit(.answer("Kilometers.", final: true))
        await ai.emit(.finished)
        var transcript = captions.feed.makeAsyncIterator()
        for n: UInt8 in 1...3 { #expect(try await transcript.next()?.bytes == Data([n])) }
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

    @Test(.timeLimit(.minutes(1)))
    func closingTheAssistantClearsTheExchangeAndKeepsTranslationLive() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let g = try await setup()
        try await g.receive(19, start.encoded)
        let captions = try await service.call(0)
        await captions.emit(.ready)
        try await g.receive(13, wake.encoded)
        let ai = try await service.call(1)
        await ai.emit(.ready)
        var updates = await g.runtime.updates().makeAsyncIterator()
        await ai.emit(.transcript("How far?", final: true))
        await ai.emit(.answer("Two miles", final: false))
        let assistant = try #require(await updates.next()?.speech.assistant)
        #expect(assistant.shared)
        #expect(assistant.phase == .responding)
        #expect(assistant.question == "How far?")
        #expect(assistant.answer == "Two miles")

        await g.runtime.stopAssistant()
        let speech = try #require(await updates.next()?.speech)
        #expect(speech.assistant == nil)
        #expect(speech.translation?.phase == .live)
        try await g.receive(19, sample(1))
        var audio = captions.feed.makeAsyncIterator()
        #expect(try await audio.next()?.bytes == Data([1]))
        await captions.emit(.caption(.init(round: "1", original: "Hi", translation: "はい", final: false)))
        #expect(await g.runtime.state.speech.translation?.line?.original == "Hi")
        await g.runtime.stopTranslation()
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

    @Test func missingAccountOrSourceBlocksVoiceAndMicRevocationEndsBothSessions() async throws {
        let g = try await setup(signedIn: false)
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

    @Test(arguments: [true, false])
    func aWorkingTranslationRestoresRetriesForLaterOutages(silent: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let g = try await setup()
        try await g.receive(19, start.encoded)
        for index in 0...3 {
            let call = try await service.call(index)
            await call.emit(.ready)
            if silent {
                await call.emit(.pong)
            } else {
                let caption = CaptionLine(round: "1", original: "line \(index)", translation: "訳", final: true)
                await call.emit(.caption(caption))
                #expect(await g.runtime.state.speech.translation?.line?.original == caption.original)
            }
            if index < 3 { await service.fail(index, with: .disconnected) }
        }
        #expect(await g.runtime.state.speech.translation?.id == sid)
        #expect(await Set(service.calls.compactMap(\.retryGroup)).count == 4)
        await g.runtime.stopTranslation()
        let history = try await g.runtime.conversations()
        #expect(history.first?.entries.count ?? 0 == (silent ? 0 : 4))
    }

    @Test func aPongNeverReplaysAnAssistantQuestionAfterDisconnect() async throws {
        let g = try await setup()
        try await g.receive(13, solo.encoded)
        let ai = try await service.call(0)
        await ai.emit(.ready)
        await ai.emit(.transcript("Hello", final: true))
        await ai.emit(.pong)
        await service.fail(0, with: .disconnected)
        let deadline = ContinuousClock.now + .seconds(1)
        while await g.runtime.state.speech.assistant != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await service.calls.count == 1)
    }

    @Test func repeatedHandshakeSuccessWithoutSpeechProgressStillExhaustsRetries() async throws {
        let g = try await setup()
        try await g.receive(19, start.encoded)
        var previous: SpeechService.Call?
        for index in 0...2 {
            let call = try await service.call(index)
            await call.emit(.ready)
            await previous?.emit(.caption(.init(round: "1", original: "old", translation: "古い", final: true)))
            #expect(await g.runtime.state.speech.translation?.line == nil)
            previous = call
            await service.fail(index, with: .timedOut)
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while await g.runtime.state.speech.translation != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await Set(service.calls.compactMap(\.retryGroup)).count == 1)
        #expect(await g.runtime.state.speech.issue == VoiceFailure.timedOut.localizedDescription)
        #expect(await g.runtime.state.connection.ready)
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
        #expect(try await ask.next()?.bytes == Data([4]))
        await g.runtime.stopTranslation()
        #expect(!ai.feed.isOpen && !renewed.feed.isOpen)
    }

    @Test(arguments: [true, false])
    func failedAssistantStartReleasesTheMicrophone(beforeReady: Bool) async throws {
        let g = try await setup()
        if beforeReady { try await g.runtime.fillDeliveryWindow() }
        try await g.receive(13, solo.encoded)
        if !beforeReady {
            let call = try await service.call(0)
            try await g.runtime.fillDeliveryWindow()
            await call.emit(.ready)
            #expect(!call.feed.isOpen)
        }
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.speech.issue != nil)
        #expect(await g.runtime.state.microphoneOwner == nil)
    }

    @Test(arguments: [true, false])
    func failedTranslationStartDoesNotWaitForTheGlasses(fromPhone: Bool) async throws {
        let g = try await setup()
        try await g.runtime.fillDeliveryWindow()
        if fromPhone { await g.runtime.startTranslation() } else { try await g.receive(19, start.encoded) }
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await g.runtime.state.speech.issue != nil)
        #expect(await g.runtime.state.microphoneOwner == nil)
    }

    @Test(.timeLimit(.minutes(1))) func voiceFailuresSeparateTransportParsingAndUnexpectedErrors() async throws {
        let g = try await setup()
        let failures: [(Error, String)] = [
            (POSIXError(.ECONNRESET), VoiceFailure.disconnected.localizedDescription),
            (URLError(.timedOut), VoiceFailure.timedOut.localizedDescription),
            (WireError.truncated, VoiceFailure.badReply.localizedDescription),
            (NSError(domain: "private", code: 7), "The voice session failed unexpectedly."),
        ]
        for (index, failure) in failures.enumerated() {
            try await g.receive(13, Message(type: 161).encoded)
            let call = try await service.call(index)
            await call.emit(.ready)
            await service.fail(index, error: failure.0)
            for await state in await g.runtime.updates() where state.lifeLog.issue != nil {
                #expect(state.lifeLog.phase == .idle)
                #expect(state.lifeLog.issue == failure.1)
                break
            }
        }
        #expect(await service.calls.count == failures.count)
    }
}

import Foundation
import Testing

@testable import ReiNeoKit

struct AudioRouterTests {
    let id = UUID()

    @Test(.timeLimit(.minutes(1)), arguments: [AudioFeature.recording, .captions, .teleprompter])
    func sharingStartsAtWakeDoesNotReplayOrDuplicateAndEndsAtSpeechEnd(feature: AudioFeature) async throws {
        let router = AudioRouter(connection: id)
        let source = try router.start(feature).session
        let primary = try #require(router.feed(source))
        try #require(router.forward(Data([1]), from: source).isEmpty)
        let ai = try router.start(.assistant, sharing: feature).session
        #expect(router.sharedInput(of: .assistant) == source)
        let assistant = try #require(router.feed(ai))
        let duplicate = try router.start(.assistant, sharing: feature)
        #expect(duplicate.duplicate && duplicate.session == ai)
        #expect(assistant === router.feed(ai))
        _ = router.forward(Data([2]), from: source)
        _ = router.forward(Data([3]), from: source)
        _ = router.forward(Data([4]), from: source)
        var base = primary.makeAsyncIterator()
        var question = assistant.makeAsyncIterator()
        for value: UInt8 in [1, 2, 3, 4] { #expect(try await base.next()?.bytes == Data([value])) }
        #expect(try await question.next()?.bytes == Data([2]))
        #expect(try await question.next()?.bytes == Data([3]))
        #expect(try await question.next()?.bytes == Data([4]))
        router.stopListening(ai)
        _ = router.forward(Data([5]), from: source)
        #expect(try await question.next() == nil)
        #expect(try await base.next()?.bytes == Data([5]))
        #expect(router.current(.assistant) == ai)
        #expect(router.sharedInput(of: .assistant) == source)
        #expect(Set(router.end(source)) == [source, ai])
        #expect(router.current(.assistant) == nil)
        #expect(router.sharedInput(of: .assistant) == nil)
    }

    @Test func missingPausedAndConflictingSourcesNeverFallBackToDedicatedInput() throws {
        let router = AudioRouter(connection: id)
        #expect(throws: AudioConflict.noSource) { try router.start(.assistant, sharing: .captions) }
        let captions = try router.start(.captions).session
        #expect(throws: AudioConflict.inUse(.captions)) { try router.start(.assistant) }
        #expect(throws: AudioConflict.inUse(.captions)) { try router.start(.muse) }
        #expect(throws: AudioConflict.noSource) { try router.start(.assistant, sharing: .recording) }
        router.pause(captions)
        #expect(throws: AudioConflict.noSource) { try router.start(.assistant, sharing: .captions) }
        #expect(router.feed(captions) == nil)
        router.resume(captions)
        let ai = try router.start(.assistant, sharing: .captions).session
        #expect(router.end(ai) == [ai])
        #expect(router.feed(captions) != nil)
    }

    @Test func confirmedStartsResolveConflictsAgainstTheSameOwner() throws {
        let router = AudioRouter(connection: id)
        let life = try router.start(.lifeLog).session
        let assistant = try router.start(.assistant)
        #expect(assistant.ended == [life])
        let captions = try router.start(.captions)
        #expect(captions.ended == [assistant.session])
        #expect(throws: AudioConflict.confirm(captions.session)) { try router.start(.answers) }
        #expect(router.current(.captions) == captions.session)
        _ = router.end(captions.session)
        let replacement = try router.start(.captions).session
        #expect(throws: AudioConflict.confirm(replacement)) {
            try router.start(.answers, approved: captions.session)
        }
        let answers = try router.start(.answers, approved: replacement)
        #expect(answers.ended == [replacement])
        #expect(router.current(.answers) == answers.session)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStalledSubscriberCannotBlockAnotherOrDrainQueuedPrivateAudioAfterPause() async throws {
        let router = AudioRouter(connection: id, capacity: 2)
        let source = try router.start(.captions).session
        let ai = try router.start(.assistant, sharing: .captions).session
        let primary = try #require(router.feed(source))
        let stalled = try #require(router.feed(ai))
        var input = primary.makeAsyncIterator()
        for value: UInt8 in [0, 1, 2] {
            let failed = router.forward(Data([value]), from: source)
            #expect(failed == (value == 2 ? [ai] : []))
            #expect(try await input.next()?.bytes == Data([value]))
        }
        var slow = stalled.makeAsyncIterator()
        await #expect(throws: AudioFeed.FeedError.overrun) { try await slow.next() }
        _ = router.forward(Data([9]), from: source)
        router.pause(source)
        #expect(try await input.next() == nil)
        router.resume(source)
        let fresh = try #require(router.feed(source))
        #expect(fresh !== primary)
        var after = fresh.makeAsyncIterator()
        _ = router.forward(Data([10]), from: source)
        #expect(try await after.next()?.bytes == Data([10]))
    }

    @Test(.timeLimit(.minutes(1)))
    func lateSamplesAndOldConnectionsDoNotLeakIntoTheNextSession() async throws {
        let router = AudioRouter(connection: id)
        let old = try router.start(.captions).session
        _ = router.end(old)
        let current = try router.start(.captions).session
        #expect(current != old)
        let feed = try #require(router.feed(current))
        var input = feed.makeAsyncIterator()
        let another = AudioRouter(connection: UUID())
        let foreign = try another.start(.captions).session
        _ = router.forward(Data([1]), from: old)
        _ = router.forward(Data([2]), from: foreign)
        _ = router.forward(Data([3]), from: current)
        #expect(try await input.next()?.bytes == Data([3]))
        _ = router.forward(Data([4]), from: current, now: .now.advanced(by: .seconds(-15)))
        await #expect(throws: AudioFeed.FeedError.expired) { try await input.next() }
        router.close()
        #expect(router.feed(current) == nil)
    }

    @Test func onlyActiveSubscribersRequireRecordingPackets() throws {
        let router = AudioRouter(connection: id)
        let source = try router.start(.recording).session
        #expect(!router.hasSubscriber(to: source))
        let ai = try router.start(.assistant, sharing: .recording).session
        #expect(router.hasSubscriber(to: source))
        #expect(!router.hasSubscriber(to: ai))
        router.stopListening(ai)
        #expect(!router.hasSubscriber(to: source))
        router.listen(ai)
        #expect(router.hasSubscriber(to: source))
        router.feed(ai)?.close()
        #expect(!router.hasSubscriber(to: source))
    }

    @Test func lifeLogBuffersAFullBurstButNotAStalledStream() async throws {
        let router = AudioRouter(connection: id)
        let key = try router.start(.lifeLog).session
        let feed = try #require(router.feed(key))
        for _ in 0..<364 { try #require(router.forward(opusSilence, from: key).isEmpty) }
        var samples = feed.makeAsyncIterator()
        for _ in 0..<364 { #expect(try await samples.next()?.bytes == opusSilence) }
        for _ in 0..<400 { try #require(router.forward(opusSilence, from: key).isEmpty) }
        #expect(router.forward(opusSilence, from: key) == [key])
        await #expect(throws: AudioFeed.FeedError.overrun) { try await samples.next() }
    }
}

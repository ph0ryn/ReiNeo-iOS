import Foundation
import Testing

@testable import ReiNeoKit

extension GlassesRuntime {
    func answerFixture(permitted: Bool) {
        state.answers.permitted = permitted
        state.answers.settings = AnswerSettings(language: "ja-JP")
    }
}

struct AnswerRuntimeTests {
    let fixture = SpeechRuntimeTests()
    private let capabilities = CapabilityPacket.response(
        "OK",
        [
            "small.aisubtitle.segment": "1.4.0.1", "small.conversationassist.main": "1.0.0.1",
        ])
    private let start = Message(type: 1, text: #"{"sid":"chat","trigger":2,"code":0}"#)
    private let sync = Message(type: 11, text: #"{"sid":"chat","state":"paused"}"#)
    private let input = Message(type: 4, text: #"{"sid":"chat","seq":1}"#, data: Data([42]))

    private func setup(_ permitted: Bool = true) async throws -> ConnectedGlasses {
        let g = try await fixture.setup()
        await g.runtime.answerFixture(permitted: permitted)
        try await g.receive(6, capabilities.encoded())
        return g
    }

    @Test func onlyAuthorizedStartsOwnTheInputAndStaleControlDoesNothing() async throws {
        let g = try await setup(false)
        try await g.receive(23, start.encoded)
        #expect(await g.runtime.state.answers.phase == .idle)
        #expect(await g.runtime.speechCapabilities["app.conversationassist.main"] == nil)
        await g.runtime.answerFixture(permitted: true)
        #expect(await g.runtime.speechCapabilities["app.conversationassist.main"] == "1.0.0.1")
        try await g.receive(23, start.encoded)
        let first = try await fixture.service.call(0)
        #expect(first.plan == .answers(language: "ja-JP", streaming: true))
        #expect(await g.runtime.state.answers.phase == .connecting)
        try await g.receive(23, input.encoded)
        await first.emit(.ready)
        try await g.receive(23, start.encoded)
        try await g.receive(23, input.encoded)
        try await g.receive(23, input.encoded)
        try await g.receive(23, CaptionWire.control("other", reason: 2).encoded)
        #expect(await g.runtime.state.answers.phase == .listening)
        await first.emit(.hint(.init(id: "a", question: "How?", answer: "Here.", final: true)))
        #expect(await g.runtime.state.answers.question == "How?")
        #expect(await g.runtime.state.answers.answer == "Here.")
        var iterator = first.feed.makeAsyncIterator()
        #expect(try await iterator.next() == Data([42]))
        await g.runtime.allowAnswers(false)
        #expect(try await iterator.next() == nil)
        #expect(await g.runtime.state.answers.phase == .idle)
        await first.emit(.hint(.init(id: "b", question: "Later", final: true)))
        #expect(await g.runtime.state.answers.question.isEmpty)
        #expect(await fixture.service.calls.count == 1)
    }

    @Test func switchingFromTranslationRequiresConsentAndStopsSharedAssistantOnlyAfterApproval() async throws {
        let g = try await setup()
        try await g.receive(19, fixture.start.encoded)
        let captions = try await fixture.service.call(0)
        await captions.emit(.ready)
        try await g.receive(13, fixture.wake.encoded)
        let assistant = try await fixture.service.call(1)
        await assistant.emit(.ready)
        try await g.receive(23, start.encoded)
        #expect(await g.runtime.state.answers.phase == .confirming)
        try await g.receive(23, AnswerWire.confirm("abandoned", accepted: true).encoded)
        await g.runtime.confirmAnswers(false)
        #expect(await g.runtime.state.answers.phase == .idle)
        #expect(captions.feed.isOpen && assistant.feed.isOpen)
        try await g.receive(23, Message(type: 1, object: ["sid": "next", "code": 33]).encoded)
        await g.runtime.confirmAnswers(true)
        let chat = try await fixture.service.call(2)
        await chat.emit(.ready)
        #expect(!captions.feed.isOpen && !assistant.feed.isOpen)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.answers.phase == .listening)
        await g.runtime.stopAnswers()
    }

    @Test func phoneChecksItsStartResultAndDoesNotReuseAnEarlierApproval() async throws {
        let g = try await setup()
        await g.runtime.startAnswers()
        let id = try #require(await g.runtime.state.answers.id)
        #expect(await g.runtime.state.answers.phase == .waitingForGlasses)
        try await g.receive(23, Message(type: 2, object: ["sid": "old", "code": 1]).encoded)
        #expect(await fixture.service.calls.isEmpty)
        try await g.receive(23, Message(type: 2, object: ["sid": id, "code": 35]).encoded)
        #expect(await g.runtime.state.answers.phase == .confirming)
        try await g.receive(23, AnswerWire.confirm(id, accepted: true).encoded)
        let call = try await fixture.service.call(0)
        await call.emit(.ready)
        await g.runtime.pauseAnswers()
        #expect(!call.feed.isOpen)
        try await g.receive(23, CaptionWire.control(id, reason: 9).encoded)
        #expect(await g.runtime.state.answers.phase == .paused)
        await g.runtime.resumeAnswers()
        let second = try await fixture.service.call(1)
        await second.emit(.ready)
        #expect(await g.runtime.state.answers.phase == .listening)
        await g.runtime.stopAnswers()
        #expect(!second.feed.isOpen)
    }

    @Test func recoveryRequiresMatchingGlassesAndConversationAndAnActiveListener() async throws {
        let g = try await setup()
        try await g.receive(23, start.encoded)
        let first = try await fixture.service.call(0)
        await first.emit(.ready)
        await g.runtime.handle(.closed(g.id, "Closed"))
        #expect(!first.feed.isOpen)
        #expect(await g.runtime.state.answers.phase == .checkingSession)
        await g.runtime.handle(.opened(g.id, g.peer))
        try await g.authenticate()
        try await g.receive(23, Message(type: 11, object: ["sid": "other", "state": "paused"]).encoded)
        try await g.receive(23, sync.encoded)
        #expect(await fixture.service.calls.count == 1)
        try await g.receive(6, capabilities.encoded())
        try await g.receive(15, fixture.settings.encoded)
        let second = try await fixture.service.call(1)
        await second.emit(.ready)
        #expect(await g.runtime.state.answers.phase == .listening)
        await g.runtime.pauseAnswers()
        await g.runtime.handle(.closed(g.id, "Closed"))
        await g.runtime.handle(.opened(g.id, g.peer))
        try await g.authenticate()
        try await g.receive(6, capabilities.encoded())
        try await g.receive(15, fixture.settings.encoded)
        try await g.receive(23, sync.encoded)
        #expect(await g.runtime.state.answers.phase == .paused)
        #expect(await fixture.service.calls.count == 2)
        try await g.receive(23, Message(type: 11, object: ["sid": "chat", "state": "idle"]).encoded)
        #expect(await g.runtime.state.answers.phase == .idle)
    }

    @Test func sameSessionNameOnDifferentGlassesCannotRestartASocket() async throws {
        let g = try await setup()
        try await g.receive(23, start.encoded)
        let first = try await fixture.service.call(0)
        await first.emit(.ready)
        await g.runtime.handle(.closed(g.id, "Closed"))
        let other = ConnectedGlasses(runtime: g.runtime)
        try await other.connect()
        await other.runtime.answerFixture(permitted: true)
        try await other.receive(6, capabilities.encoded())
        try await other.receive(15, fixture.settings.encoded)
        try await other.receive(23, sync.encoded)
        #expect(await fixture.service.calls.count == 1)
        #expect(await other.runtime.state.answers.phase == .idle)
    }
}

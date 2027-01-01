import Foundation
import Testing

@testable import ReiNeoKit

struct LifeLogRuntimeTests {
    private let suite = "ReiNeoTests.LifeLog." + UUID().uuidString
    let speech = SpeechRuntimeTests()
    let wake = Message(type: 161)
    let enabled = Message(type: 21, text: #"{"cmd":"life_log_switch","payload":{"mode":1,"value":1}}"#)
    let accepted = Message(type: 21, text: #"{"cmd":"life_log_switch_result","payload":{"value":0,"mode":0,"data":""}}"#)

    private func makeRuntime() throws -> GlassesRuntime {
        let defaults = try #require(UserDefaults(suiteName: suite))
        return GlassesRuntime(voice: speech.service.client, defaults: defaults)
    }

    private func clean() { UserDefaults.standard.removePersistentDomain(forName: suite) }

    @Test func successfulResultOnMFiConfirmsTheBLERequestWithoutASeparateSwitchReport() async throws {
        defer { clean() }
        let g = try await speech.setup(runtime: makeRuntime())
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        await g.runtime.setLifeLog(true, delay: 2)
        let guide = try await guideFrame(g)
        try await g.input(.bytes(.mfi, #require(guide.acknowledgment).encode()))
        let frames = try await g.frames(on: 15)
        let request = try #require(frames.first)
        #expect(try request.payload == LifeLogWire.change(true, delay: 2).encoded)
        try await g.input(.bytes(.mfi, #require(request.acknowledgment).encode()))
        #expect(await g.runtime.state.lifeLog.pending == true)
        #expect(await !g.runtime.state.lifeLogSwitchOn)

        try await g.receive(15, accepted.encoded, on: .mfi)
        #expect(await g.runtime.state.info.lifeLog == true)
        #expect(await g.runtime.state.lifeLogSwitchOn)
        #expect(await g.runtime.state.lifeLog.pending == nil)
        #expect(await g.runtime.state.lifeLog.issue == nil)
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        #expect(await speech.service.calls.isEmpty)

        await g.runtime.handle(.closed(g.id, "Disconnected"))
        #expect(await g.runtime.state.info.lifeLog == nil)
        #expect(await g.runtime.state.lifeLogSwitchOn)
        let next = try ConnectedGlasses(runtime: makeRuntime(), peer: g.peer)
        try await next.connect()
        #expect(await next.runtime.state.lifeLogSwitchOn)
    }

    @Test func lastReportedSwitchSurvivesReconnectWithoutSendingOrConfirmingIt() async throws {
        defer { clean() }
        let g = try ConnectedGlasses(runtime: makeRuntime())
        try await g.connect()
        #expect(await !g.runtime.state.lifeLogSwitchOn)
        try await g.receive(15, enabled.encoded)
        await g.runtime.handle(.closed(g.id, "Disconnected"))
        #expect(await g.runtime.state.info.lifeLog == nil)
        #expect(await g.runtime.state.lifeLogSwitchOn)

        let next = try ConnectedGlasses(runtime: makeRuntime(), peer: g.peer)
        try await next.connect()
        #expect(await next.runtime.state.info.lifeLog == nil)
        #expect(await next.runtime.state.lifeLogSwitchOn)
        #expect(try await !next.messages(on: 15).contains { $0.type == 20 })
        #expect(await next.runtime.state.lifeLogBlocker != nil)
        await next.runtime.setLifeLog(false, delay: 2)
        #expect(try await next.messages(on: 15) == [LifeLogWire.change(false, delay: 2)])
        try await next.receive(15, accepted.encoded)
        #expect(await next.runtime.state.info.lifeLog == false)
        #expect(await next.runtime.state.lifeLog.pending == nil)
        #expect(await next.runtime.state.lifeLog.issue == nil)
        #expect(await !next.runtime.state.lifeLogSwitchOn)
        #expect(try await !makeRuntime().state.lifeLogSwitchOn)

        try await next.receive(15, enabled.encoded)
        #expect(await next.runtime.state.info.lifeLog == true)
        #expect(try await makeRuntime().state.lifeLogSwitchOn)
    }

    @Test func unreportedSessionShowsOnWithoutSavingOrBlockingTheNextStart() async throws {
        defer { clean() }
        let g = try await speech.setup(runtime: makeRuntime())
        try await g.receive(13, wake.encoded)
        #expect(await g.runtime.state.lifeLog.phase == .connecting)
        #expect(await g.runtime.state.lifeLogSwitchOn)
        #expect(await g.runtime.state.info.lifeLog == nil)
        #expect(try await !makeRuntime().state.lifeLogSwitchOn)
        await g.runtime.stopLifeLog()
        #expect(await !g.runtime.state.lifeLogSwitchOn)
        try await g.receive(13, wake.encoded)
        #expect(await g.runtime.state.lifeLogSwitchOn)
        await g.runtime.setLifeLog(false, delay: 2)
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        #expect(await g.runtime.state.lifeLog.pending == false)
    }

    private func guideFrame(_ g: ConnectedGlasses) async throws -> Frame {
        let guide = try LifeLogWire.guide().encoded
        let frames = try await g.frames(on: 15)
        return try #require(frames.first { $0.payload == guide })
    }

    @Test func onlyAStartRequestFromTheGlassesBeginsTranscription() async throws {
        defer { clean() }
        let g = try await speech.setup(runtime: makeRuntime())
        try await g.receive(15, Message.command(21, "life_log_switch", value: 0).encoded)
        await g.runtime.setLifeLog(true, delay: 2)
        let guide = try await guideFrame(g)
        try await g.input(.bytes(.ble, #require(guide.acknowledgment).encode()))
        try await g.receive(15, accepted.encoded)
        #expect(await g.runtime.state.info.lifeLog == true)
        #expect(await speech.service.calls.isEmpty)
        #expect(await g.runtime.state.lifeLog.phase == .idle)

        try await g.receive(13, wake.encoded)
        #expect(await g.runtime.state.lifeLog.phase == .connecting)
        #expect(await g.runtime.state.lifeLog.issue == nil)
        await g.runtime.stopLifeLog()
    }

    @Test func turningLifeLogOffStopsAudioAndDeclinesStartsBeforeAndAfterConfirmation() async throws {
        defer { clean() }
        let g = try await speech.setup(runtime: makeRuntime())
        try await g.receive(15, enabled.encoded)
        try await g.receive(13, wake.encoded)
        let log = try await speech.service.call(0)
        await log.emit(.ready)
        await g.runtime.setLifeLog(false, delay: 2)
        #expect(!log.feed.isOpen)
        #expect(await g.runtime.state.lifeLog.pending == false)
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        try await g.receive(13, wake.encoded)
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        try await g.receive(15, accepted.encoded)
        #expect(await g.runtime.state.info.lifeLog == false)
        #expect(await g.runtime.state.lifeLog.pending == nil)
        try await g.receive(13, wake.encoded)
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        #expect(await speech.service.calls.count == 1)
    }

    @Test func aDisabledMicrophoneBlocksTheSwitchAndStartRequests() async throws {
        let g = try await speech.setup()
        let disabled = Message(
            type: 4, text: #"{"generalSettings":{"productModel":"RayNeo iO","privacyConfig":{"mic_switch":0}}}"#)
        try await g.receive(15, disabled.encoded)
        await g.runtime.setLifeLog(true, delay: 2)
        #expect(await g.runtime.state.lifeLog.pending == nil)
        #expect(await g.runtime.state.lifeLog.issue?.contains("microphone") == true)
        try await g.receive(13, wake.encoded)
        #expect(try await g.messages(on: 13) == [LifeLogWire.stop(started: false)])
        #expect(await speech.service.calls.isEmpty)
    }

    @Test func resultsAreIgnoredUntilTheSwitchRequestIsSent() async throws {
        defer { clean() }
        let g = try await speech.setup(runtime: makeRuntime())
        try await g.receive(15, accepted.encoded)
        #expect(await g.runtime.state.info.lifeLog == nil)
        #expect(await g.runtime.state.lifeLog.issue == nil)
        await g.runtime.setLifeLog(true, delay: 4)
        let guide = try await guideFrame(g)
        let wrong = try Frame(number: guide.number, bus: 6, payload: Data(), isAck: true).encode()
        await g.input(.bytes(.ble, wrong))
        try await g.receive(15, accepted.encoded)
        #expect(try await g.messages(on: 15).isEmpty)
        #expect(await g.runtime.state.info.lifeLog == nil)
        #expect(await g.runtime.state.lifeLog.pending == true)
        #expect(try await !makeRuntime().state.lifeLogSwitchOn)
        try await g.input(.bytes(.ble, #require(guide.acknowledgment).encode()))
        #expect(try await g.messages(on: 15) == [LifeLogWire.change(true, delay: 4)])
        try await g.receive(15, enabled.encoded)
        #expect(await g.runtime.state.info.lifeLog == true)
        #expect(await g.runtime.state.lifeLog.pending == nil)
        #expect(await speech.service.calls.isEmpty)
    }

    @Test func missingAndNonIntegerResultCodesLeaveTheRequestPending() async throws {
        defer { clean() }
        let g = try await speech.setup(runtime: makeRuntime())
        await g.runtime.setLifeLog(false, delay: 2)
        for payload in [[:], ["value": false], ["value": true], ["value": "0"], ["value": 0.5]] as [[String: Any]] {
            let result = try Message(type: 21, object: ["cmd": "life_log_switch_result", "payload": payload])
            try await g.receive(15, result.encoded)
            #expect(await g.runtime.state.lifeLog.pending == false)
            #expect(await g.runtime.state.info.lifeLog == nil)
            #expect(await g.runtime.state.lifeLog.issue == nil)
        }
        try await g.receive(15, Message.command(21, "life_log_switch", value: 0).encoded)
        #expect(await g.runtime.state.lifeLog.pending == nil)
        #expect(await g.runtime.state.info.lifeLog == false)
    }

    @Test func foldedGlassesRejectTheChangeWithoutSavingIt() async throws {
        defer { clean() }
        let g = try await speech.setup(runtime: makeRuntime())
        await g.runtime.setLifeLog(true, delay: 2)
        let guide = try await guideFrame(g)
        try await g.input(.bytes(.ble, #require(guide.acknowledgment).encode()))
        try await g.receive(15, Message.command(21, "life_log_switch_result", value: 2).encoded)
        #expect(await g.runtime.state.lifeLog.pending == nil)
        #expect(await g.runtime.state.lifeLog.issue?.contains("temples") == true)
        #expect(await g.runtime.state.info.lifeLog == nil)
        #expect(try await !makeRuntime().state.lifeLogSwitchOn)
    }

    @Test func translationTakesTheMicButKeepsTheGlassesSettingAndConfirmedDictation() async throws {
        defer { clean() }
        defer { try? FileManager.default.removeItem(at: speech.folder) }
        let g = try await speech.setup(runtime: makeRuntime())
        try await g.receive(15, enabled.encoded)
        try await g.receive(13, wake.encoded)
        let log = try await speech.service.call(0)
        guard case .lifeLog(let language, let task) = log.plan else {
            Issue.record("Expected a Life Log connection")
            return
        }
        #expect(language == "ja-JP")
        #expect(task.count == 32)
        try await g.receive(13, Message(type: 3, data: Data([1])).encoded)
        await log.emit(.ready)
        try await g.receive(13, wake.encoded)
        try await g.receive(13, Message(type: 164, data: Data([2])).encoded)
        try await g.receive(13, Message(type: 163, text: #"{"taskId":"old"}"#, data: Data([3])).encoded)
        try await g.receive(
            13, Message(type: 163, text: #"{"frameCount":1,"vpuMask":1,"vadMask":0}"#, data: opusSilence).encoded)
        var receiver = log.feed.makeAsyncIterator()
        let packet = try await receiver.next()
        #expect(packet?.bytes == opusSilence)
        #expect(packet?.activity == .init(vpu: true, vad: false))
        await log.emit(.dictation(round: "1", text: "First", final: true))
        await log.emit(.dictation(round: "1", text: "Repeated", final: true))
        await log.emit(.dictation(round: "2", text: "Partial", final: false))
        try await g.receive(19, speech.start.encoded)
        let translation = try await speech.service.call(1)
        await translation.emit(.ready)
        #expect(!log.feed.isOpen && translation.feed.isOpen)
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        #expect(await g.runtime.state.info.lifeLog == true)
        await log.emit(.dictation(round: "2", text: "Stale", final: true))
        let history = try await g.runtime.conversations()
        #expect(history.first?.kind == .lifeLog)
        #expect(history.first?.entries.map(\.input) == ["First"])
        await g.runtime.stopTranslation()
    }

    @Test func exitOnlyAcceptsTheCurrentTaskAndDrainsFinalText() async throws {
        defer { try? FileManager.default.removeItem(at: speech.folder) }
        let g = try await speech.setup()
        try await g.receive(13, wake.encoded)
        let log = try await speech.service.call(0)
        await log.emit(.ready)
        try await g.receive(13, Message(type: 165, text: #"{"taskId":"old","rc":1}"#).encoded)
        #expect(log.feed.isOpen)
        try await g.receive(13, Message(type: 3, data: opusSilence).encoded)
        try await g.receive(13, Message(type: 165, text: #"{"rc":1}"#).encoded)
        #expect(!log.feed.isOpen)
        #expect(!log.feed.send(Data([3]), at: .now))
        var samples = log.feed.makeAsyncIterator()
        #expect(try await samples.next()?.bytes == opusSilence)
        #expect(try await samples.next() == nil)
        #expect(await g.runtime.state.lifeLog.phase == .finishing)
        await log.emit(.dictation(round: "final", text: "Last phrase", final: true))
        await log.emit(.finished)
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        #expect(try await g.runtime.conversations().first?.entries.first?.input == "Last phrase")
    }

    @Test func assistantCanTakeTheMicrophoneWhileLifeLogAwaitsFinalText() async throws {
        defer { try? FileManager.default.removeItem(at: speech.folder) }
        let g = try await speech.setup()
        try await g.receive(13, wake.encoded)
        let log = try await speech.service.call(0)
        await log.emit(.ready)
        try await g.receive(13, Message(type: 165, text: #"{"rc":1}"#).encoded)
        try await g.receive(13, speech.solo.encoded)
        let assistant = try await speech.service.call(1)
        await assistant.emit(.ready)
        try await g.receive(13, Message(type: 3, data: Data([7])).encoded)
        #expect(assistant.feed.send(Data([8]), at: .now))
        var samples = assistant.feed.makeAsyncIterator()
        #expect(try await samples.next()?.bytes == Data([7]))
        #expect(await g.runtime.state.lifeLog.phase == .finishing)
        await log.emit(.dictation(round: "last", text: "Final phrase", final: true))
        await log.emit(.finished)
        #expect(try await g.runtime.conversations().first?.entries.first?.input == "Final phrase")
        #expect(assistant.feed.isOpen)
        await g.runtime.stopAssistant()
    }

    @Test func anExpiredJournalCannotCancelAConcurrentAssistantAnswer() async throws {
        defer { try? FileManager.default.removeItem(at: speech.folder) }
        let g = try await speech.setup()
        try await g.receive(13, wake.encoded)
        let log = try await speech.service.call(0)
        await log.emit(.ready)
        await log.emit(.dictation(round: "one", text: "Saved", final: true))
        #expect(await g.completionChanges().isEmpty)
        try await g.receive(13, Message(type: 165, text: #"{"rc":1}"#).encoded)
        try await g.receive(13, Message(type: 165, text: #"{"rc":1}"#).encoded)
        let pending = await g.completionChanges()
        try #require(pending.began.count == 1 && pending.ended.isEmpty)
        let journal = pending.began[0]
        guard case .lifeLog = journal else {
            Issue.record("Expected Life Log completion")
            return
        }
        try await g.receive(13, speech.solo.encoded)
        let ai = try await speech.service.call(1)
        await ai.emit(.ready)
        await ai.emit(.thinking)
        let answer = try #require(await g.completionChanges().began.first)
        await g.runtime.handle(.completionExpired(journal))
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        #expect(await g.runtime.state.lifeLog.issue != nil)
        #expect(await g.runtime.state.speech.assistant?.phase == .thinking)
        await log.emit(.dictation(round: "last", text: "Late", final: true))
        #expect(try await g.runtime.conversations().first?.entries.map(\.input) == ["Saved"])
        await g.runtime.stopAssistant()
        #expect(await g.completionChanges() == .init(ended: [answer]))
    }

    @Test func endingOneSessionDiscardsQueuedAudioAndKeepsTheGlassesSetting() async throws {
        defer { clean() }
        let g = try await speech.setup(runtime: makeRuntime())
        try await g.receive(15, enabled.encoded)
        try await g.receive(13, wake.encoded)
        let log = try await speech.service.call(0)
        await log.emit(.ready)
        try await g.receive(13, Message(type: 3, data: opusSilence).encoded)
        try await g.receive(13, Message(type: 165, text: #"{"rc":1}"#).encoded)
        await g.runtime.stopLifeLog()
        var samples = log.feed.makeAsyncIterator()
        #expect(try await samples.next() == nil)
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        #expect(await g.runtime.state.info.lifeLog == true)
    }

    @Test func aJournalEntryCannotBeDeletedUntilItsLastTranscriptArrives() async throws {
        defer { try? FileManager.default.removeItem(at: speech.folder) }
        let g = try await speech.setup()
        try await g.receive(13, wake.encoded)
        let log = try await speech.service.call(0)
        await log.emit(.ready)
        await log.emit(.dictation(round: "1", text: "First", final: true))
        let id = try #require(try await g.runtime.conversations().first?.id)
        try await g.receive(13, Message(type: 165, text: #"{"rc":1}"#).encoded)
        #expect(await g.completionChanges() == .init(began: [.lifeLog(id)]))
        await #expect(throws: HistoryError.stillActive) { try await g.runtime.deleteConversation(id) }
        await log.emit(.dictation(round: "2", text: "Last", final: true))
        #expect(await g.completionChanges().isEmpty)
        await log.emit(.finished)
        #expect(try await g.runtime.conversations().first?.entries.map(\.input) == ["First", "Last"])
        #expect(await g.completionChanges() == .init(ended: [.lifeLog(id)]))
        try await g.runtime.deleteConversation(id)
        #expect(try await g.runtime.conversations().isEmpty)
    }

    @Test func hiddenLifeLogOnlyResendsAfterUnconfirmedDelivery() async throws {
        defer { clean() }
        let g = try await speech.setup(runtime: makeRuntime())
        try await g.receive(15, enabled.encoded)
        try await g.receive(13, wake.encoded)
        let log = try await speech.service.call(0)
        await log.emit(.ready)
        let hidden = try LifeLogWire.viewing(false)
        #expect(try await g.messages(on: 13).contains(hidden))
        await g.runtime.setForeground(false)
        await g.runtime.setForeground(true)
        #expect(try await g.messages(on: 13).isEmpty)
        await g.runtime.advanceDeliveryTimeout()
        await g.runtime.showLifeLog(false)
        let resent = try await g.frames(on: 13)
        #expect(try resent.map { try Message(decoding: $0.payload) } == [hidden])
        let ack = try #require(resent.first?.acknowledgment)
        try await g.input(.bytes(.ble, ack.encode()))
        await g.runtime.advanceDeliveryTimeout()
        await g.runtime.showLifeLog(false)
        #expect(try await g.messages(on: 13).isEmpty)
        await g.runtime.showLifeLog(true)
        #expect(try await g.messages(on: 13) == [LifeLogWire.viewing(true)])
        await g.runtime.stopLifeLog()
    }

    @Test func failedLifeLogStartDoesNotBeginTranscription() async throws {
        defer { clean() }
        let g = try await speech.setup(runtime: makeRuntime())
        try await g.receive(13, wake.encoded)
        let call = try await speech.service.call(0)
        try await g.runtime.fillDeliveryWindow()
        await call.emit(.ready)
        let state = await g.runtime.state
        #expect(state.lifeLog.phase == .idle)
        #expect(state.lifeLog.issue != nil)
        #expect(state.microphoneOwner == nil)
        #expect(!call.feed.isOpen)
        #expect(!state.diagnostics.contains { $0.message == "Life Log transcription started" })
    }

    @Test(arguments: [true, false])
    func declinedBackgroundTimeLeavesNoClaimAndAllowsFinalText(foreground: Bool) async throws {
        defer {
            clean()
            try? FileManager.default.removeItem(at: speech.folder)
        }
        let g = try await speech.setup(runtime: makeRuntime())
        await g.runtime.setForeground(foreground)
        try await g.receive(13, wake.encoded)
        let call = try await speech.service.call(0)
        await call.emit(.ready)
        try await g.receive(13, Message(type: 165, text: #"{"rc":1}"#).encoded)
        let job = try #require(await g.completionChanges().began.first)
        await g.runtime.handle(.completionDeclined(job))
        #expect(await g.runtime.completions.isEmpty)
        #expect(await g.runtime.state.lifeLog.phase == .finishing)
        await call.emit(.dictation(round: "1", text: "Saved", final: true))
        await call.emit(.finished)
        #expect(try await g.runtime.conversations().first?.entries.map(\.input) == ["Saved"])
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        #expect(await g.completionChanges().isEmpty)
    }
}

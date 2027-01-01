import Foundation
import Testing

@testable import ReiNeoKit

extension GlassesRuntime {
    func recordingRequestForTest() -> RecordingStart? { recording?.request }
    func delayRecordingTimer() throws {
        let session = try #require(recording)
        session.lastProgress = .now.advanced(by: .seconds(-11))
    }
    func checkRecordingIdleTime(_ duration: Duration) throws {
        let session = try #require(recording)
        checkRecordingProgress(session.audio, .recording, at: session.lastProgress.advanced(by: duration))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct RecordingRuntimeTests {
    let speech = SpeechRuntimeTests()
    var root: URL { speech.folder }
    let begin = Message(type: 1, text: #"{"uuid":"g","sid":"s","action":1,"type":1,"mode":1}"#)
    let end = Message(type: 4, text: #"{"uuid":"g","action":1,"code":1}"#)
    let wake = Message(type: 1, text: #"{"rc":7,"mode":1}"#)
    let sample = Message(type: 3, text: #"{"uuid":"g","sid":"s","dataType":" 1 "}"#, data: opusSilence)
    let idle = Message(type: 12, text: #"{"action":2,"total_items":0,"hasPendingData":false,"items":[]}"#)

    private func makeGlasses() -> ConnectedGlasses {
        ConnectedGlasses(
            runtime: GlassesRuntime(
                voice: speech.service.client, recordings: RecordingLibrary(directory: root)))
    }

    func reportRecorder(to g: ConnectedGlasses) async throws {
        let apps = Message(
            type: 100, text: #"{"cmd":"sync_apps","payload":{"data":{"apps":[{"pkgName":"com.rayneo.liteos.recorder"}]}}}"#)
        try await g.receive(15, speech.settings.encoded)
        try await g.receive(15, apps.encoded)
    }

    func setup() async throws -> ConnectedGlasses {
        let g = makeGlasses()
        await g.runtime.configureSpeechFixture(history: root)
        try await g.connect()
        try await reportRecorder(to: g)
        return g
    }

    func wait(_ g: ConnectedGlasses, for phase: RecordingState.Phase) async throws {
        for await state in await g.runtime.updates() {
            let snapshot = state.recording
            if snapshot.phase == phase && (phase != .idle || snapshot.pendingSaves == 0) { return }
            if snapshot.phase == .idle, phase != .idle {
                Issue.record("Recording ended before \(phase): \(snapshot.issue ?? "no reported issue")")
                return
            }
        }
        try Task.checkCancellation()
        Issue.record("Expected recording to reach \(phase)")
    }

    @Test func waveformFollowsTheVisiblePageWhileTheArchiveContinuesInBackground() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        await g.runtime.setForeground(true)
        var meter = await g.runtime.recordingLevels().makeAsyncIterator()
        await g.runtime.startRecording()
        try await wait(g, for: .starting)
        #expect(try await g.messages(on: 14).filter { $0.type == 14 }.isEmpty)
        let request = try #require(await g.runtime.recordingRequestForTest())
        try await g.receive(14, request.message(result: 1).encoded)
        let packet = try Message(type: 3, object: ["uuid": request.id, "dataType": 1], data: opusSilence)
        try await g.receive(14, packet.encoded)
        #expect(await meter.next() == .samples([0]))
        await g.runtime.setForeground(false)
        #expect(await meter.next() == .samples([]))
        try await g.receive(14, packet.encoded)
        await g.runtime.setForeground(true)
        try await g.receive(14, packet.encoded)
        #expect(await meter.next() == .samples([0]))
        let updates = try await g.messages(on: 14).filter { $0.type == 14 }
        let visible = try RecordingWire.foreground(true, viewing: true)
        #expect(try updates == [visible, RecordingWire.foreground(false, viewing: false), visible])
        try await g.receive(14, RecordingWire.Control.stop.message(request.id).encoded)
        try await wait(g, for: .idle)
        #expect(await meter.next() == .samples([]))
        #expect(try await g.runtime.recordings.list().first?.duration == 0.06)
    }

    @Test func waveformIgnoresOfflineDataAndStartsFreshAfterAPause() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        await g.runtime.setForeground(true)
        var meter = await g.runtime.recordingLevels().makeAsyncIterator()
        try await g.receive(14, begin.encoded)
        try await wait(g, for: .recording)
        var full = sample
        full.data = Data()
        for _ in 0...RecordingLevel.capacity { full.data += opusSilence }
        try await g.receive(14, full.encoded)
        #expect(await meter.next() == .samples(Array(repeating: 0, count: RecordingLevel.capacity)))
        try await g.receive(14, RecordingWire.Control.pause.message("g").encoded)
        #expect(await meter.next() == .samples([]))
        try await g.receive(14, sample.encoded)
        try await g.receive(14, RecordingWire.Control.resume.message("g").encoded)
        try await g.receive(14, Message(type: 3, text: #"{"uuid":"g","dataType":2}"#, data: full.data).encoded)
        try await g.receive(14, sample.encoded)
        #expect(await meter.next() == .samples([0]))
        try await g.receive(14, end.encoded)
        try await wait(g, for: .idle)
        #expect(try await g.messages(on: 14).filter { $0.type == 14 }.count == 1)
        #expect(try await g.runtime.recordings.list().first?.duration == Double(RecordingLevel.capacity + 2) / 50)
    }

    @Test func aMeterDecodeFailureDoesNotInterruptTheRecording() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        await g.runtime.setForeground(true)
        var meter = await g.runtime.recordingLevels().makeAsyncIterator()
        try await g.receive(14, begin.encoded)
        try await wait(g, for: .recording)
        // The duration is valid, but the padding exceeds the remaining packet length.
        var bad = sample
        bad.data[2] = 239
        try await g.receive(14, bad.encoded)
        #expect(await meter.next() == .unavailable)
        #expect(await g.runtime.state.recording.phase == .recording)
        try await g.receive(14, sample.encoded)
        #expect(await meter.next() == .samples([0]))
        try await g.receive(14, end.encoded)
        try await wait(g, for: .idle)
        #expect(try await g.runtime.recordings.list().first?.duration == 0.04)
    }

    @Test func leavingTheLastWaveformDoesNotStopTheRecording() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        await g.runtime.setForeground(true)
        try await g.receive(14, begin.encoded)
        try await wait(g, for: .recording)
        let views = [await g.runtime.recordingLevels(), await g.runtime.recordingLevels()]
        for view in views {
            let observing = Task { for await _ in view {} }
            observing.cancel()
            await observing.value
        }
        let hidden = try RecordingWire.foreground(true, viewing: false)
        let visible = try RecordingWire.foreground(true, viewing: true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var updates: [Message] = []
        while updates.count < 3 && ContinuousClock.now < deadline {
            updates += try await g.messages(on: 14).filter { $0.type == 14 }
            await Task.yield()
        }
        #expect(updates == [hidden, visible, hidden])
        try await g.receive(14, sample.encoded)
        try await g.receive(14, end.encoded)
        try await wait(g, for: .idle)
        #expect(try await g.runtime.recordings.list().first?.duration == 0.02)
    }

    @Test(arguments: [false, true])
    func earlyRecordingWaitsForMicrophoneSettingsUnlessStopped(stopped: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = makeGlasses()
        try await g.connect()
        try await g.receive(14, begin.encoded)
        #expect(await g.runtime.state.recording.phase == .idle)
        #expect(try await g.messages(on: 14).allSatisfy { $0.type != 1 })
        if stopped { try await g.receive(14, end.encoded) }
        try await g.receive(15, speech.settings.encoded)
        if stopped {
            #expect(await g.runtime.state.recording.phase == .idle)
            #expect(try await g.runtime.recordings.list().isEmpty)
            return
        }
        try await wait(g, for: .recording)
        let replies = try await g.messages(on: 14).filter { $0.type == 1 }
        #expect(try replies == [RecordingStart(begin).message(result: 1)])
        try await g.receive(14, sample.encoded)
        try await g.receive(14, end.encoded)
        try await wait(g, for: .idle)
        #expect(try await g.runtime.recordings.list().first?.duration == 0.02)
        #expect(await speech.service.calls.isEmpty)
    }

    @Test func microphoneOffBlocksBothStartsAndEnablingItDoesNotResumeCapture() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        let disabled = Message(
            type: 4, text: #"{"generalSettings":{"productModel":"RayNeo iO","privacyConfig":{"mic_switch":0}}}"#)
        try await g.receive(15, disabled.encoded)
        #expect(await g.runtime.state.recordingControls.blocker != nil)
        await g.runtime.startRecording()
        #expect(await g.runtime.state.recording.phase == .idle)
        try await g.receive(14, begin.encoded)
        let replies = try await g.messages(on: 14).filter { $0.type == 1 }
        #expect(try replies == [RecordingStart(begin).message(result: 21)])
        try await g.receive(14, sample.encoded)
        #expect(await g.runtime.state.recording.issue != nil)
        #expect(await g.runtime.state.recording.phase == .idle)
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.recordingControls == .start)
        try await g.receive(14, Message(type: 5, text: #"{"uuid":"g","state":1}"#).encoded)
        try await g.receive(14, sample.encoded)
        #expect(await g.runtime.state.recording.phase == .idle)
        #expect(try await g.runtime.recordings.list().isEmpty)
    }

    @Test func eachInventoryCheckSuspendsThePreviousPermissionForUnmarkedAudio() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        try await g.receive(14, idle.encoded)
        try await g.receive(14, begin.encoded)
        try await wait(g, for: .recording)
        #expect(await g.runtime.state.recording.inventory == nil)
        let unmarked = Message(type: 3, text: #"{"uuid":"g"}"#, data: opusSilence)
        try await g.receive(14, unmarked.encoded)
        try await g.receive(14, sample.encoded)
        try await g.receive(14, idle.encoded)
        try await g.receive(14, unmarked.encoded)
        await g.runtime.checkRecordings()
        await g.runtime.checkRecordings()
        #expect(await g.runtime.state.recording.inventory == nil)
        try await g.receive(14, unmarked.encoded)
        try await g.receive(14, Message(type: 12, text: #"{"action":2,"items":[]}"#).encoded)
        #expect(await g.runtime.state.recording.inventory == nil)
        try await g.receive(14, unmarked.encoded)
        try await g.receive(14, end.encoded)
        try await wait(g, for: .idle)
        let requests = try await g.messages(on: 14).filter { $0.type == 12 }
        #expect(try requests == [RecordingWire.inventory(), RecordingWire.inventory()])
        #expect(try await g.runtime.recordings.list().first?.duration == 0.04)
    }

    @Test func inventoryTimeoutCanBeRetriedWithoutInterruptingARecording() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        try await g.receive(14, begin.encoded)
        try await wait(g, for: .recording)
        #expect(await g.runtime.state.recording.inventoryRead == .checking)
        await g.runtime.inventoryExpired()
        guard case .failed = await g.runtime.state.recording.inventoryRead else {
            Issue.record("Expected a recording list error")
            return
        }
        #expect(await g.runtime.state.recording.phase == .recording)
        try await g.receive(14, sample.encoded)
        await g.runtime.checkRecordings()
        try await g.receive(14, idle.encoded)
        await g.runtime.inventoryExpired()
        #expect(await g.runtime.state.recording.inventory?.pending == false)
        await g.runtime.checkRecordings()
        await g.runtime.handle(.closed(g.id, "Lost connection"))
        try await wait(g, for: .idle)
        await g.runtime.inventoryExpired()
        #expect(await g.runtime.state.recording.inventoryRead == .idle)
        #expect(try await g.runtime.recordings.list().first?.duration == 0.02)
    }

    @Test func aStalledRecordingReleasesTheMicrophoneAndKeepsTheCompletedPackets() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        try await g.receive(14, begin.encoded)
        try await wait(g, for: .recording)
        try await g.receive(14, sample.encoded)
        try await g.runtime.checkRecordingIdleTime(.seconds(9))
        #expect(await g.runtime.state.recording.phase == .recording)
        try await g.runtime.checkRecordingIdleTime(.seconds(10))
        try await wait(g, for: .idle)
        #expect(await g.runtime.state.recording.issue != nil)
        let saved = try await g.runtime.recordings.list()
        #expect(saved.first?.complete == false)
        #expect(saved.first?.duration == 0.02)
        let replies = try await g.messages(on: 14)
        #expect(replies.filter { $0.type == 4 }.count == 1)
        #expect(await g.runtime.state.connection.ready)
    }

    enum LateEvent: CaseIterable { case packet, stopFromGlasses, stopFromPhone, pauseFromGlasses, pauseFromPhone }

    @Test(arguments: LateEvent.allCases)
    func aDelayedTimerCannotHideAGapInTheRecording(_ event: LateEvent) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        try await g.receive(14, begin.encoded)
        try await wait(g, for: .recording)
        try await g.receive(14, sample.encoded)
        try await g.runtime.delayRecordingTimer()
        switch event {
        case .packet: try await g.receive(14, sample.encoded)
        case .stopFromGlasses: try await g.receive(14, end.encoded)
        case .stopFromPhone: await g.runtime.stopRecording()
        case .pauseFromGlasses: try await g.receive(14, RecordingWire.Control.pause.message("g").encoded)
        case .pauseFromPhone: await g.runtime.pauseRecording()
        }
        #expect(await g.runtime.state.recording.phase == .idle)
        if event != .stopFromGlasses { try await g.receive(14, end.encoded) }
        try await wait(g, for: .idle)
        let saved = try await g.runtime.recordings.list()
        #expect(saved.first?.duration == 0.02)
        #expect(saved.first?.complete == false)
        #expect(await g.runtime.state.recording.issue?.contains("10 seconds") == true)
        let replies = try await g.messages(on: 14).filter { $0.type == 4 }
        #expect(replies.count == 1)
        #expect(try replies.first?.object().integer("action") == (event == .stopFromGlasses ? 2 : 1))
    }

    @Test func aPauseDoesNotCountAgainstTheDeadlineForResumedAudio() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        try await g.receive(14, begin.encoded)
        try await wait(g, for: .recording)
        try await g.receive(14, sample.encoded)
        try await g.receive(14, RecordingWire.Control.pause.message("g").encoded)
        try await g.runtime.delayRecordingTimer()
        try await g.receive(14, RecordingWire.Control.resume.message("g").encoded)
        try await g.receive(14, sample.encoded)
        try await g.receive(14, end.encoded)
        try await wait(g, for: .idle)
        let saved = try await g.runtime.recordings.list()
        #expect(saved.first?.duration == 0.04)
        #expect(saved.first?.complete == true)
        #expect(await g.runtime.state.recording.issue == nil)
    }

    @Test func invalidStopOrPauseDoesNotEndCapture() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        try await g.receive(14, begin.encoded)
        try await wait(g, for: .recording)
        try await g.receive(14, sample.encoded)
        try await g.receive(14, Message(type: 8, text: #"{"uuid":"g","action":true}"#).encoded)
        try await g.receive(14, Message(type: 4, text: #"{"uuid":"g","action":1,"code":true}"#).encoded)
        #expect(await g.runtime.state.recording.phase == .recording)
        try await g.receive(14, end.encoded)
        try await wait(g, for: .idle)
    }

    @Test func staleDamagedPacketsDontInterruptANewRecordingOrHideMissingAudio() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        try await g.receive(14, begin.encoded)
        try await wait(g, for: .recording)
        let stale = Message(type: 3, text: #"{"uuid":"old","dataType":1}"#, data: Data([0]))
        try await g.receive(14, stale.encoded)
        #expect(await g.runtime.state.recording.phase == .recording)
        try await g.receive(14, end.encoded)
        try await wait(g, for: .idle)
        #expect(await g.runtime.state.recording.issue?.contains("No audio") == true)
    }

    @Test func deniedOrStaleStartsCannotActivateAnAssistantInput() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        await g.runtime.startRecording()
        try await wait(g, for: .starting)
        let request = try #require(await g.runtime.recordingRequestForTest())
        let stale = try Message(type: 1, object: ["action": 2, "code": 1, "sid": "other", "uuid": request.id])
        try await g.receive(14, stale.encoded)
        try await g.receive(13, wake.encoded)
        #expect(await g.runtime.state.speech.assistant == nil)
        try await g.receive(14, request.message(result: 14).encoded)
        #expect(await g.runtime.state.recording.issue?.contains("temples") == true)
        await g.runtime.handle(.closed(g.id, "offline"))
        try await wait(g, for: .idle)
    }

    @Test func phoneInitiatedCaptureWaitsForMatchingResponsesAndIgnoresPausedSamples() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        await g.runtime.startRecording()
        try await wait(g, for: .starting)
        let request = try #require(await g.runtime.recordingRequestForTest())
        try await g.receive(14, Message(type: 1, text: #"{"uuid":"other","action":2,"code":1}"#).encoded)
        let packet = try Message(type: 3, object: ["uuid": request.id, "dataType": 1], data: opusSilence)
        try await g.receive(14, packet.encoded)
        #expect(await g.runtime.state.recording.phase == .starting)
        try await g.receive(14, request.message(result: 1).encoded)
        try await g.receive(14, packet.encoded)
        await g.runtime.pauseRecording()
        try await g.receive(14, RecordingWire.Control.pause.message(request.id, response: true).encoded)
        #expect(await g.runtime.state.recording.phase == .paused)
        try await g.receive(14, packet.encoded)
        await g.runtime.resumeRecording()
        try await g.receive(14, RecordingWire.Control.resume.message(request.id, response: true).encoded)
        await g.runtime.markRecording()
        try await g.receive(14, packet.encoded)
        await g.runtime.stopRecording()
        try await g.receive(14, packet.encoded)
        try await g.receive(14, RecordingWire.Control.stop.message(request.id, response: true).encoded)
        try await wait(g, for: .idle)
        let items = try await g.runtime.recordings.list()
        #expect(items.count == 1)
        #expect(items.first?.duration == 0.04)
        #expect(items.first?.markers == [0.02])
        #expect(items.first?.complete == true)
    }

    @Test func assistantGetsOnlyLivePacketsDuringItsQuestionAndReleasesOnPause() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        try await g.receive(14, begin.encoded)
        try await wait(g, for: .recording)
        try await g.receive(14, sample.encoded)
        try await g.receive(14, begin.encoded)
        try await g.receive(13, wake.encoded)
        let ai = try await speech.service.call(0)
        await ai.emit(.ready)
        let stale = Data([0xf8, 9]) + Data(count: 238)
        try await g.receive(14, Message(type: 3, text: #"{"uuid":"old","dataType":1}"#, data: stale).encoded)
        try await g.receive(14, Message(type: 3, text: #"{"uuid":"g","dataType":2}"#, data: stale).encoded)
        try await g.receive(
            14, Message(type: 3, text: #"{"uuid":"g","dataType":3}"#, data: opusSilence + opusSilence).encoded)
        var listener = ai.feed.makeAsyncIterator()
        #expect(try await listener.next()?.bytes == opusSilence)
        #expect(try await listener.next()?.bytes == opusSilence)
        try await g.receive(14, RecordingWire.Control.pause.message("g").encoded)
        #expect(!ai.feed.isOpen)
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.recording.phase == .paused)
        try await g.receive(14, end.encoded)
        try await wait(g, for: .idle)
        #expect(try await g.runtime.recordings.list().first?.duration == 0.06)
    }

    @Test func linkLossEndsCaptureWithoutDiscardingQueuedAudioOrReplayingIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(14, begin.encoded, on: .mfi)
        try await wait(g, for: .recording)
        try await g.receive(14, sample.encoded, on: .mfi)
        await g.runtime.handle(.accessory(g.id, .disconnected))
        try await wait(g, for: .idle)
        let saved = try await g.runtime.recordings.list()
        #expect(saved.first?.complete == false)
        #expect(saved.first?.duration == 0.02)
        #expect(await g.runtime.state.connection.ready)
        try await g.receive(14, idle.encoded)
        #expect(await g.runtime.state.recording.inventory?.total == 0)
    }

    @Test(arguments: [true, false])
    func failedRecordingStartReleasesTheRecorder(fromPhone: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let g = try await setup()
        try await g.runtime.fillDeliveryWindow()
        if fromPhone { await g.runtime.startRecording() } else { try await g.receive(14, begin.encoded) }
        for await state in await g.runtime.updates() where state.recording.phase != .preparing {
            #expect(state.recording.phase == .idle)
            #expect(state.recording.issue != nil)
            #expect(state.microphoneOwner == nil)
            break
        }
        await g.runtime.stopRecording()
        await g.runtime.interruptRecording()
        try await wait(g, for: .idle)
    }
}

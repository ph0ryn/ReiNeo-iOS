import Foundation
import Testing

@testable import ReiNeoKit

extension GlassesRuntime {
    fileprivate var promptWindow: (alarm: ContinuousClock.Instant, expiry: ContinuousClock.Instant)? {
        guard let prompter, let alarm = prompter.timeout.end else { return nil }
        return (alarm, prompter.expires)
    }

    fileprivate func setScriptSendBlocked(_ blocked: Bool) {
        state.connection = blocked ? .unlinking("RayNeo") : .connected("RayNeo")
    }
}

struct TeleprompterTests {
    let script = PromptScript(title: "Greeting", text: "Good morning!\nWelcome to Tokyo.\n東京へようこそ。")
    let idle = Message(
        type: 10,
        text:
            #"{"action":2,"did":"","version":"1.1","state":3,"code":0,"pageOffset":0,"highLightOffset":0,"elapsedSeconds":0,"checksum":"","countdown":0,"scroll":0,"speed":150,"gear":0,"depth":0,"size":0,"width":0,"leading":0}"#
    )

    @Test func offlineScriptLibraryPreservesNamesAndBodyIncludingLineBreaks() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = ScriptLibrary(directory: folder)
        #expect(try await library.list().isEmpty)
        try await library.save(script)
        let other = ScriptLibrary(directory: folder)
        let saved = try await other.list()
        #expect(saved == [script])
        var edit = script
        edit.text += "\nThank you!"
        try await other.save(edit)
        #expect(try await library.list() == [edit])
        try await library.delete(script.id)
        #expect(try await other.list().isEmpty)
        edit.text = " \n "
        await #expect(throws: ScriptError.invalid) { try await other.save(edit) }
    }

    @Test func transferHonorsRangesAndNeedsACompleteSuccessfulReceipt() throws {
        let sender = try FileSender(id: "script", filename: "script.txt", bus: 17, data: Data(0...99))
        var file = FileUpload(sender)
        let wrong = Transfer.request(.init(id: "unknown", number: 0, offset: 0, size: 100))
        #expect(try file.accept(wrong) == nil)
        let last = Transfer.request(.init(id: "script", number: 7, offset: 45, size: 90))
        let tail = try #require(try file.accept(last))
        #expect(tail == .data(.init(id: "script", number: 7, offset: 45, size: 55), Data(45...99)))
        #expect(try file.accept(last) == tail)
        #expect(file.sent == 55)
        #expect(throws: WireError.malformed) { try file.accept(.done("script", error: nil)) }
        _ = try file.accept(.request(.init(id: "script", number: 4, offset: 0, size: 55)))
        #expect(file.sent == 100 && !file.finished)
        _ = try file.accept(.done("script", error: nil))
        #expect(file.finished)
    }

    @Test func stateReadbackAndCommandsUseFlattenedFieldsAndNoAudioWithoutFollowing() throws {
        let report = try PromptReport(idle)
        #expect(report.state == .idle && report.layout.speed == 150)
        let sender = try script.file()
        #expect(sender.info.bus == 17 && sender.info.md5 == Data(script.text.utf8).fileChecksum)
        #expect(sender.info.name == script.id.compact)
        #expect(sender.info.id != sender.info.name)
        let start = try PromptWire.start(sender.info, mode: .manual, layout: report.layout)
        let body = try start.object()
        #expect(body["action"] as? Int == 1 && start.type == 2)
        #expect(body["scroll"] as? Int == 3 && body["speed"] as? Int == 150)
        #expect(body["total"] as? Int == script.text.utf8.count)
        #expect(body["position"] == nil && body["highLightOffset"] as? Int == 0)
        let chunks = try PromptWire.audio(Data(repeating: 1, count: 480))
        #expect(chunks.map(\.count) == [240, 240])
        #expect(throws: WireError.malformed) { try PromptWire.audio(Data(count: 241)) }
    }

    @Test func speechProgressIsLocalForwardOnlyAndUnicodeSafe() throws {
        var reader = PromptReader(script.text, mode: .followSpeech)
        #expect(reader.hear("Unrelated text") == nil)
        #expect(reader.hear("good morning")?.highlight == 12)
        #expect(reader.hear("GOOD MORNING") == nil)
        #expect(reader.hear("welcome to Tokyo")?.page == 14)
        #expect(reader.hear("東京へようこそ")?.page == 32)
        #expect(reader.hear("welcome to Tokyo") == nil)
        var symbols = PromptReader("🌏 Hello!\nA café in Zürich", mode: .followSpeech)
        #expect(symbols.hear("Hello")?.highlight == "🌏 Hello".utf8.count)
        #expect(symbols.hear("a cafe in Zurich")?.page == "🌏 Hello!\n".utf8.count)
    }

    @Test func manualAndSpeechOffsetsAddressTheUploadedUTF8Bytes() {
        let first = "ReiNeo 🎙️\n"
        let second = "日本語の表示テストです。\n"
        let source = first + second + "Third line"
        var reader = PromptReader(source, mode: .followSpeech)
        #expect(reader.length == source.utf8.count)
        let a = PromptPosition(page: first.utf8.count, highlight: first.utf8.count)
        let b = PromptPosition(page: (first + second).utf8.count, highlight: (first + second).utf8.count)
        #expect(reader.move(from: .start, forward: true) == a)
        #expect(reader.hear("日本語") == .init(page: a.page, highlight: a.page + "日本語".utf8.count))
        #expect(reader.move(from: a, forward: true) == b)
        #expect(reader.move(from: b, forward: false) == a)
        #expect(reader.move(from: a, forward: false) == .start)
    }

    func playing(_ state: Int = 1, for script: PromptScript, mode: PromptMode = .manual) throws -> Message {
        var response = try idle.object()
        response["state"] = state
        response["did"] = script.id.compact
        response["checksum"] = try script.file().info.md5
        response["scroll"] = mode.rawValue
        return try Message(type: 10, object: response)
    }

    func open(_ g: ConnectedGlasses, mode: PromptMode = .manual) async throws {
        await g.runtime.presentScript(script, mode: mode)
        #expect(await g.runtime.state.prompt.phase == .checking)
        try await g.receive(20, idle.encoded)
    }

    func upload(_ g: ConnectedGlasses, mode: PromptMode = .manual, earlyReceipt: Bool = false) async throws {
        try await open(g, mode: mode)
        try await g.receive(20, startResponse(code: 1, for: script).encoded)
        let id = try #require(await g.runtime.state.prompt.transferID)
        try await g.receive(17, Transfer.ack(id).encoded())
        try await g.receive(17, Transfer.request(.init(id: id, number: 1, offset: 0, size: 4096)).encoded())
        if earlyReceipt { try await g.receive(20, receipt().encoded) }
        try await g.receive(17, Transfer.done(id, error: nil).encoded())
        if !earlyReceipt {
            try await g.receive(20, playing(4, for: script, mode: mode).encoded)
            #expect(await g.runtime.state.prompt.phase == .transferring)
            try await g.receive(20, receipt().encoded)
        }
        #expect(await g.runtime.state.prompt.phase == .starting)
    }

    func receipt() throws -> Message {
        try Message(
            type: 2,
            object: [
                "action": 2, "did": script.id.compact, "code": 7, "total": script.text.utf8.count,
            ])
    }

    func startResponse(code: Int, for document: PromptScript) throws -> Message {
        try Message(
            type: 2,
            object: [
                "action": 2, "did": document.id.compact, "checksum": document.file().info.md5, "code": code,
            ])
    }

    @Test func anUnsendableOfferEndsTheTransferImmediately() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        try await open(g)
        await g.runtime.setScriptSendBlocked(true)
        try await g.runtime.receivePrompt(startResponse(code: 1, for: script), on: .ble)
        #expect(await g.runtime.state.prompt.phase == .idle)
        #expect(await g.runtime.state.prompt.issue == "Couldn’t send the script offer.")
    }

    @Test func documentIdentityIsAcceptedBeforeAnyFileBytesAreSent() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        try await open(g)
        #expect(try await g.messages(on: 20).map(\.type) == [10, 2])
        #expect(await g.runtime.state.prompt.transferID == nil)
        try await g.receive(20, startResponse(code: 1, for: .init(title: "Old", text: "Other")).encoded)
        try await g.receive(20, receipt().encoded)
        #expect(try await g.frames(on: 17).isEmpty)
        var changed = script
        changed.text += "Revised"
        try await g.receive(20, startResponse(code: 1, for: changed).encoded)
        #expect(await g.runtime.state.prompt.issue != nil)
        #expect(try await g.frames(on: 17).isEmpty)
    }

    @Test(arguments: [false, true])
    func displayWaitsForFileReceiptAndMatchingPreview(earlyReceipt: Bool) async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        try await upload(g, earlyReceipt: earlyReceipt)
        let frames = try await g.frames(on: 17)
        #expect(frames.map(\.needsAck) == [false, false])
        let preview = try playing(4, for: script)
        try await g.receive(20, receipt().encoded)
        #expect(try await g.messages(on: 20).isEmpty)
        try await g.receive(20, preview.encoded)
        let requests = try await g.messages(on: 20)
        #expect(requests.map(\.type) == [3])
        let cue = try #require(requests.first).object()
        #expect(cue["action"] as? Int == 1)
        #expect(cue["did"] as? String == script.id.compact)
        #expect(try cue["checksum"] as? String == script.file().info.md5)
        #expect(cue["code"] as? Int == 1 && cue["scroll"] as? Int == 3)
        #expect(cue["pageOffset"] as? Int == 0 && cue["highLightOffset"] as? Int == 0)
        #expect(cue["total"] as? Int == script.text.utf8.count)
        #expect(cue["manualHighLightLines"] == nil && cue["constantDisabledLines"] == nil)
        try await g.receive(20, preview.encoded)
        try await g.receive(20, playing(3, for: script).encoded)
        #expect(try await g.messages(on: 20).isEmpty)
        #expect(await g.runtime.state.prompt.phase == .starting)
        #expect(await g.runtime.state.prompt.listening == false)
    }

    @Test func foldedTemplesStopTheStartImmediately() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        try await open(g)
        _ = try await g.messages(on: 20)
        try await g.receive(20, startResponse(code: 18, for: script).encoded)
        let prompt = await g.runtime.state.prompt
        #expect(prompt.phase == .idle)
        #expect(prompt.issue?.contains("temples") == true)
        #expect(try await g.messages(on: 20).isEmpty)
    }

    @Test func malformedStatesAndFailedRepliesCannotAuthorizePlayback() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        try await upload(g)
        var reply = try playing(for: script).object()
        reply["state"] = true
        try await g.receive(20, Message(type: 10, object: reply).encoded)
        #expect(await g.runtime.state.prompt.phase == .starting)
        reply["state"] = 1
        reply["code"] = 5
        try await g.receive(20, Message(type: 10, object: reply).encoded)
        #expect(await g.runtime.state.prompt.phase == .starting)
        reply["state"] = 4
        reply["code"] = 0
        try await g.receive(20, Message(type: 10, object: reply).encoded)
        try await g.receive(
            20,
            Message(
                type: 3,
                object: [
                    "did": script.id.compact, "action": 2, "code": 5,
                ]
            ).encoded)
        #expect(await g.runtime.state.prompt.phase == .idle)
        #expect(await g.runtime.state.prompt.issue?.contains("code 5") == true)
    }

    @Test func aWrongReceiptLengthCannotStartThePreview() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        try await open(g)
        try await g.receive(20, startResponse(code: 1, for: script).encoded)
        var invalid = try receipt().object()
        invalid["total"] = script.text.utf16.count
        try await g.receive(20, Message(type: 2, object: invalid).encoded)
        #expect(await g.runtime.state.prompt.phase == .idle)
        #expect(await g.runtime.state.prompt.issue?.contains("length") == true)
    }

    @Test func pendingOrCancelledDocumentsDoNotAcceptProgressFromAnotherSession() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        var pending = try idle.object()
        pending["did"] = UUID().compact
        pending["checksum"] = "other"
        await g.runtime.presentScript(script, mode: .manual)
        try await g.receive(20, Message(type: 10, object: pending).encoded)
        #expect(await g.runtime.state.prompt.phase == .idle)
        #expect(try await g.messages(on: 20).map(\.type) == [10])
        try await open(g)
        try await g.receive(20, startResponse(code: 1, for: script).encoded)
        let transferID = try #require(await g.runtime.state.prompt.transferID)
        await g.runtime.stopScript()
        try await g.receive(20, receipt().encoded)
        try await g.receive(17, Transfer.done(transferID, error: nil).encoded())
        try await g.receive(20, playing(4, for: script).encoded)
        #expect(try await g.messages(on: 20).map(\.type).contains(3) == false)
        #expect(await g.runtime.state.prompt.phase == .idle)
    }

    func transfer(_ g: ConnectedGlasses, mode: PromptMode = .manual) async throws {
        try await upload(g, mode: mode)
        try await g.receive(20, playing(4, for: script, mode: mode).encoded)
        try await g.receive(20, playing(for: script, mode: mode).encoded)
        #expect(await g.runtime.state.prompt.phase == .playing)
    }

    @Test func failedMovesPreserveReadingPositionAndAllowSpeechRetry() async throws {
        let fixture = SpeechRuntimeTests()
        let g = try await fixture.setup()
        try await transfer(g, mode: .followSpeech)
        let follow = try await fixture.service.call(0)
        await follow.emit(.ready)
        #expect(await !follow.publishes(.transcript("Unrelated text", final: true), in: g.runtime))
        _ = try await g.messages(on: 20)
        await g.runtime.setScriptSendBlocked(true)
        await g.runtime.moveScript(forward: true)
        #expect(await g.runtime.state.prompt.position == .start)
        await follow.emit(.transcript("Welcome to Tokyo", final: true))
        #expect(await g.runtime.state.prompt.position == .start)
        #expect(try await g.messages(on: 20).isEmpty)
        await g.runtime.setScriptSendBlocked(false)
        await follow.emit(.transcript("Good morning", final: true))
        #expect(await g.runtime.state.prompt.position.highlight == 12)
        await follow.emit(.transcript("Welcome to Tokyo", final: true))
        #expect(await g.runtime.state.prompt.position.page == 14)
        #expect(try await g.messages(on: 20).map(\.type) == [8, 8])
        await g.runtime.stopScript()
    }

    @Test func manualMoveReadsTheDisplayedPositionAndStillAcceptsMovesFromGlasses() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        try await transfer(g)
        _ = try await g.messages(on: 20)
        await g.runtime.moveScript(forward: true)
        let request = try #require(try await g.messages(on: 20).first { $0.type == 8 })
        var echo = try request.object()
        echo["action"] = 2
        echo["code"] = 1
        try await g.receive(20, Message(type: 8, object: echo).encoded)
        #expect(try await g.messages(on: 20).map(\.type) == [10])
        try await g.receive(20, playing(for: script).encoded)
        #expect(await g.runtime.state.prompt.position == .start)

        try await g.receive(20, request.encoded)
        #expect(await g.runtime.state.prompt.position == PromptPosition(page: 14, highlight: 14))
        #expect(try await g.messages(on: 20).isEmpty)
    }

    @Test func confirmedManualScriptUsesNoInputAndDoesNotResumeAfterDisconnect() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        try await transfer(g)
        await g.runtime.pauseScript()
        try await g.receive(20, playing(2, for: script).encoded)
        #expect(await g.runtime.state.prompt.phase == .paused)
        await g.runtime.resumeScript()
        try await g.receive(20, playing(for: script).encoded)
        #expect(await g.runtime.state.prompt.phase == .playing)
        await g.runtime.handle(.closed(g.id, "Disconnected"))
        #expect(await g.runtime.state.prompt.script == nil)
        #expect(await g.runtime.state.prompt.issue != nil)
    }

    @Test func speechTrackingAndSharedAssistantReceiveSeparateOpusPackets() async throws {
        let fixture = SpeechRuntimeTests()
        let g = try await fixture.setup()
        try await transfer(g, mode: .followSpeech)
        let follow = try await fixture.service.call(0)
        #expect(follow.plan == .recognition("ja-JP"))
        await follow.emit(.ready)
        try await g.receive(13, Message(type: 1, text: #"{"rc":7,"mode":3}"#).encoded)
        let ai = try await fixture.service.call(1)
        await ai.emit(.ready)
        let first = Data(repeating: 3, count: 240)
        let second = Data(repeating: 7, count: 240)
        try await g.receive(20, Message(type: 9, data: first + second).encoded)
        var shared = ai.feed.makeAsyncIterator()
        var reading = follow.feed.makeAsyncIterator()
        for sample in [first, second] {
            #expect(try await shared.next()?.bytes == sample)
            #expect(try await reading.next()?.bytes == sample)
        }
        await follow.emit(.transcript("Good morning", final: true))
        #expect(await g.runtime.state.prompt.position.highlight == 12)
        await g.runtime.stopScript()
        #expect(!ai.feed.isOpen && !follow.feed.isOpen)
        #expect(await g.runtime.state.speech.assistant == nil)
    }

    @Test func unrelatedActiveScriptAndFailedTransferNeverStartOrReplaceAScript() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.presentScript(script, mode: .manual)
        try await g.receive(20, playing(for: .init(title: "Other", text: "Private")).encoded)
        #expect(await g.runtime.state.prompt.script == nil)
        #expect(await g.runtime.state.prompt.issue != nil)
        await g.runtime.presentScript(script, mode: .manual)
        try await g.receive(20, idle.encoded)
        try await g.receive(20, startResponse(code: 1, for: script).encoded)
        let id = try #require(await g.runtime.state.prompt.transferID)
        try await g.receive(17, Transfer.cancel(id, "busy").encoded())
        #expect(await g.runtime.state.prompt.script == nil)
        #expect(await g.runtime.state.prompt.issue != nil)
    }

    @Test(arguments: [PromptMode.manual, .automatic])
    func nonSpeechScriptsOnlyTrackLineOffsets(mode: PromptMode) {
        var reader = PromptReader("東京\r\nCafé", mode: mode)
        #expect(reader.hear("東京") == nil)
        #expect(reader.move(from: .start, forward: true)?.page == "東京\r\n".utf8.count)
    }

    @Test func onlyNewRangesExtendTheTransferWithoutReplacingAnEarlierAlarm() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        try await open(g)
        try await g.receive(20, startResponse(code: 1, for: script).encoded)
        let id = try #require(await g.runtime.state.prompt.transferID)
        let before = try #require(await g.runtime.promptWindow)
        let range = try Transfer.request(.init(id: id, number: 1, offset: 0, size: 4096)).encoded()
        try await g.receive(17, range)
        let after = try #require(await g.runtime.promptWindow)
        #expect(before.alarm == after.alarm)
        #expect(before.expiry < after.expiry)
        try await g.receive(17, range)
        #expect(await g.runtime.promptWindow?.expiry == after.expiry)
        try await g.receive(17, Transfer.done(id, error: nil).encoded())
        let finished = try #require(await g.runtime.promptWindow)
        #expect(finished.expiry < after.expiry)
        await g.runtime.stopScript()
    }

    @Test func aManualSeekCanRewindPastExpandedAndMultibyteCharacters() {
        let prefix = String(repeating: "a", count: 500) + "Straße\n"
        var reader = PromptReader(prefix + "東京", mode: .followSpeech)
        reader.seek(prefix.utf8.count)
        #expect(reader.hear("東京")?.highlight == reader.length)
        reader.seek(500)
        #expect(reader.hear("STRASSE")?.highlight == prefix.utf8.count - 1)
        reader.seek(0)
        #expect(reader.hear("aa")?.highlight == 2)
    }

    @Test func failedScriptStartDoesNotWaitForAReply() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.presentScript(script, mode: .manual)
        try await g.runtime.fillDeliveryWindow()
        try await g.receive(20, idle.encoded)
        #expect(await g.runtime.state.prompt.phase == .idle)
        #expect(await g.runtime.state.prompt.issue != nil)
    }
}

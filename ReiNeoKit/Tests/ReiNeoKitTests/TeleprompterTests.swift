import Foundation
import Testing

@testable import ReiNeoKit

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
        let start = try PromptWire.start(script, mode: .manual, layout: report.layout)
        let body = try start.object()
        #expect(body["action"] as? Int == 1 && start.type == 2)
        #expect(body["scroll"] as? Int == 3 && body["speed"] as? Int == 150)
        #expect(body["total"] as? Int == script.text.utf16.count)
        #expect(body["position"] == nil && body["highLightOffset"] as? Int == 0)
        let chunks = try PromptWire.audio(Data(repeating: 1, count: 480))
        #expect(chunks.map(\.count) == [240, 240])
        #expect(throws: WireError.malformed) { try PromptWire.audio(Data(count: 241)) }
    }

    @Test func speechProgressIsLocalForwardOnlyAndUnicodeSafe() throws {
        var reader = PromptReader(script.text)
        #expect(reader.hear("Unrelated text") == nil)
        #expect(reader.hear("good morning")?.highlight == 12)
        #expect(reader.hear("GOOD MORNING") == nil)
        #expect(reader.hear("welcome to Tokyo")?.page == 14)
        #expect(reader.hear("東京へようこそ")?.page == 32)
        #expect(reader.hear("welcome to Tokyo") == nil)
        var symbols = PromptReader("🌏 Hello!\nA café in Zürich")
        #expect(symbols.hear("Hello")?.highlight == 8)
        #expect(symbols.hear("a cafe in Zurich")?.page == 10)
    }

    func playing(_ state: Int = 1, for script: PromptScript, mode: PromptMode = .manual) throws -> Message {
        var response = try idle.object()
        response["state"] = state
        response["did"] = script.id.compact
        response["checksum"] = try script.file().info.md5
        response["scroll"] = mode.rawValue
        return try Message(type: 10, object: response)
    }

    func transfer(_ g: ConnectedGlasses, mode: PromptMode = .manual) async throws {
        await g.runtime.presentScript(script, mode: mode)
        #expect(await g.runtime.state.prompt.phase == .checking)
        try await g.receive(20, idle.encoded)
        let id = try #require(await g.runtime.state.prompt.transferID)
        try await g.receive(17, Transfer.ack(id).encoded())
        try await g.receive(17, Transfer.request(.init(id: id, number: 1, offset: 0, size: 4096)).encoded())
        try await g.receive(17, Transfer.done(id, error: nil).encoded())
        #expect(await g.runtime.state.prompt.phase == .starting)
        try await g.receive(20, playing(for: script, mode: mode).encoded)
        #expect(await g.runtime.state.prompt.phase == .playing)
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
            #expect(try await shared.next() == sample)
            #expect(try await reading.next() == sample)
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
        let id = try #require(await g.runtime.state.prompt.transferID)
        try await g.receive(17, Transfer.cancel(id, "busy").encoded())
        #expect(await g.runtime.state.prompt.script == nil)
        #expect(await g.runtime.state.prompt.issue != nil)
    }
}

import Foundation
import Testing

@testable import ReiNeoKit

struct CaptionControlTests {
    private let fixture = SpeechRuntimeTests()

    @Test func changingDirectionDoesNotResumePausedAudioOrRestartASharedAssistant() async throws {
        let g = try await active()
        await g.runtime.pauseTranslation()
        try await g.receive(19, command(13))
        try await g.receive(19, command(20, revision: 4))
        #expect(await g.runtime.state.speech.translation?.settings.direction == .ahead)
        #expect(await g.runtime.state.speech.translation?.phase == .paused)
        #expect(await fixture.service.calls.count == 1)
        await g.runtime.resumeTranslation()
        let translator = try await fixture.service.call(1)
        await translator.emit(.ready)
        try await g.receive(13, fixture.wake.encoded)
        let ai = try await fixture.service.call(2)
        await ai.emit(.ready)
        try await g.receive(19, command(13, id: "other", value: "around", revision: 4))
        try await g.receive(19, command(20, id: "other", revision: 5))
        let fresh = try await fixture.service.call(3)
        #expect(!translator.feed.isOpen && ai.feed.isOpen && fresh.feed.isOpen)
        #expect(await g.runtime.state.speech.translation?.settings.direction == .around)
        try await g.receive(19, fixture.sample(8))
        var source = ai.feed.makeAsyncIterator()
        #expect(try await source.next()?.bytes == Data([8]))
        await g.runtime.stopTranslation()
    }

    @Test func expiredAndConflictingSettingsCannotBeCommitted() throws {
        var controls = CaptionControls()
        var settings = CaptionSettings()
        let time = ContinuousClock.now
        func body(_ packet: Data) throws -> [String: Any] { try Message(decoding: packet).object() }
        let request = try body(command(13))
        let ack = try body(command(20, revision: 4))
        let first = try controls.receive(13, request, sid: "s", settings: &settings, now: time)
        #expect(try controls.receive(13, request, sid: "s", settings: &settings, now: time) == first)
        let conflict = try controls.receive(13, body(command(13, value: "around")), sid: "s", settings: &settings)
        #expect(try conflict?.object()["code"] as? Int == 47)
        let pending = try controls.receive(13, body(command(13, id: "second")), sid: "s", settings: &settings)
        #expect(try pending?.object()["code"] as? Int == 60)
        _ = try controls.receive(20, ack, sid: "s", settings: &settings, now: time.advanced(by: .seconds(12)))
        #expect(settings.direction == .around)
        _ = try controls.receive(13, request, sid: "s", settings: &settings)
        _ = try controls.receive(20, ack, sid: "s", settings: &settings)
        let stale = try controls.receive(
            13, body(command(13, id: "old", revision: 2)), sid: "s", settings: &settings)
        #expect(try stale?.object()["code"] as? Int == 46)
        #expect(settings.direction == .ahead)
    }

    @Test func idleSnapshotCancelsAStartThatIsStillWaitingForReports() async throws {
        let g = ConnectedGlasses(runtime: GlassesRuntime(voice: fixture.service.client))
        await g.runtime.configureSpeechFixture(history: fixture.folder)
        try await g.connect()
        try await g.receive(19, fixture.start.encoded)
        #expect(await g.runtime.wakes.count == 1)
        let idle = try Message(type: 23, object: ["sid": "s", "business": "translation", "state": "idle"])
        try await g.receive(19, idle.encoded)
        #expect(await g.runtime.wakes.isEmpty)
        try await g.receive(6, CapabilityPacket.response("OK", ["small.aisubtitle.segment": "1.4.0.1"]).encoded())
        try await g.receive(15, fixture.settings.encoded)
        #expect(await g.runtime.state.speech.translation == nil)
        await g.runtime.stopTranslation()
    }

    private func active() async throws -> ConnectedGlasses {
        let g = try await fixture.setup()
        try await g.receive(19, fixture.start.encoded)
        let service = try await fixture.service.call(0)
        await service.emit(.ready)
        _ = try await g.messages(on: 19)
        return g
    }

    private func command(
        _ type: UInt32, sid: String = "s", business: String = "translation", id: String = "direction",
        field: String = "direction", value: String = "ahead", revision: Int = 3
    ) throws -> Data {
        var body: [String: Any] = ["sid": sid, "business": business, "request_id": id]
        body[type == 20 ? "revision" : "base_revision"] = revision
        if type == 13 {
            body["field"] = field
            body["value"] = value
        }
        return try Message(type: type, object: body).encoded
    }

    @Test func settingsRepliesAreScopedToTheRequestAndCommittedOnlyByTheMatchingBusinessAck() async throws {
        let g = try await active()
        try await g.receive(19, command(13))
        let replies = try await g.messages(on: 19)
        let result = try #require(replies.first)
        #expect(result.type == 19)
        let body = try result.object()
        #expect(body["code"] as? Int == 1)
        #expect(body["proposed_revision"] as? Int == 4)
        #expect(try body.nested("effective")?["direction"] as? String == "ahead")
        let first = try await fixture.service.call(0)
        try await g.receive(19, command(21, sid: "other"))
        try await g.receive(19, command(21, business: "transcription"))
        try await g.receive(19, command(21, id: "other"))
        try await g.receive(19, command(21, id: ""))
        #expect(try await g.messages(on: 19).isEmpty)
        try await g.receive(19, command(21))
        #expect(try await g.messages(on: 19) == [result])
        try await g.receive(19, command(20, revision: 3))
        try await g.receive(19, command(20, id: "other", revision: 4))
        #expect(first.feed.isOpen)
        try await g.receive(19, command(20, revision: 4))
        let next = try await fixture.service.call(1)
        #expect(!first.feed.isOpen)
        #expect(await g.runtime.state.speech.translation?.id == "s")
        guard case .translation(let settings) = next.plan else {
            Issue.record("Expected a translation session")
            return
        }
        let wire = VoiceWire(
            service: .translation(settings, .init(vendor: "AZURE", access: .direct, token: "")), language: "en-US",
            account: "test")
        let roles = try Protobuf(Protobuf(Protobuf(wire.config()).bytes(7)).bytes(2)).messages(6)
        #expect(try roles.map { try $0.text(1) } == ["host", "guest"])
        try await g.receive(19, command(20, revision: 4))
        #expect(next.feed.isOpen)
        await g.runtime.stopTranslation()
        _ = try await g.messages(on: 19)
        try await g.receive(19, command(21))
        #expect(try await g.messages(on: 19).isEmpty)
    }

    @Test func badSettingsDoNotMoveTheRevisionOrChangeTheCaptureSource() async throws {
        let g = try await active()
        for (field, code) in [("source_language", 43), ("unknown", 41), ("audio_source", 52)] {
            try await g.receive(19, command(13, id: field, field: field, value: "phone"))
            let results = try await g.messages(on: 19)
            let reply = try #require(results.first).object()
            #expect(reply["code"] as? Int == code)
            #expect(reply["proposed_revision"] as? Int == 3)
            #expect(try reply.nested("effective")?["direction"] as? String == "omni_single")
        }
        #expect(await fixture.service.calls.count == 1)
        await g.runtime.stopTranslation()
    }

    @Test func aSnapshotCannotResumeUserPausedInputOrAffectAnotherSession() async throws {
        let g = try await active()
        func snapshot(_ id: String, _ state: String) throws -> Data {
            try Message(type: 23, object: ["sid": id, "state": state, "business": "translation", "query_id": "q"])
                .encoded
        }
        try await g.receive(19, snapshot("s", "paused"))
        #expect(await g.runtime.state.speech.translation?.phase == .paused)
        try await g.receive(19, snapshot("other", "idle"))
        #expect(await g.runtime.state.speech.translation != nil)
        try await g.receive(19, snapshot("s", "idle"))
        #expect(await g.runtime.state.speech.translation == nil)
    }

    @Test func packetReportIncludesOnlyAcceptedAudioAndOnlyTheMostRecentSession() async throws {
        let g = try await active()
        try await g.receive(19, fixture.sample(1))
        try await g.receive(19, fixture.sample(1))
        try await g.receive(19, fixture.sample(3))
        try await g.receive(19, CaptionWire.control("s", reason: 1).encoded)
        let report = try Message(type: 26, object: ["sid": "s", "opus_packet_count": 3])
        try await g.receive(19, report.encoded)
        let messages = await g.runtime.state.diagnostics.map(\.message)
        #expect(messages.contains { $0.contains("2 of 3") })
        try await g.receive(19, report.encoded)
        #expect(await g.runtime.state.diagnostics.filter { $0.message.contains("2 of 3") }.count == 1)
        #expect(await g.runtime.state.speech.translation == nil)
    }
}

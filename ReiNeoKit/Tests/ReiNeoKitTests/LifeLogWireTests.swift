import Foundation
import Testing

@testable import ReiNeoKit

struct LifeLogWireTests {
    @Test func activityMetadataSurvivesQueueingAndRevocationDropsIt() async throws {
        let router = AudioRouter(connection: UUID())
        let owner = try router.start(.lifeLog).session
        let feed = try #require(router.feed(owner))
        let flags = VoiceActivity(vpu: false, vad: true)
        router.forward(opusSilence, from: owner, activity: flags)
        var reader = feed.makeAsyncIterator()
        let item = try await reader.nextSample()
        #expect(item?.activity == flags && item?.bytes == opusSilence)
        router.forward(opusSilence, from: owner, activity: flags)
        router.end(owner)
        #expect(try await reader.nextSample() == nil)
    }

    private func reply(_ body: Data, task: String = "session") -> Data {
        var data = Data()
        data.integer(1, UInt32(9))
        data.blob(2, Data(task.utf8))
        data.blob(6, body)
        return data
    }

    @Test func respectsTaskIdentityAndFinalUtterances() throws {
        let wire = VoiceWire(service: .lifeLog("session"), language: "en-US", account: "a")
        var line = Data()
        line.blob(1, Data("guest".utf8))
        line.blob(2, Data("A note".utf8))
        line.integer(3, UInt32(1))
        line.blob(4, Data("round-1".utf8))
        var content = Data()
        content.integer(1, UInt32(1))
        content.blob(2, line)
        #expect(try wire.events(reply(content, task: "old")).isEmpty)
        #expect(
            try wire.events(reply(content)) == [
                .dictation(round: "round-1", text: "A note", final: true)
            ])
        let end = Data([8, 2, 26, 2, 8, 1])
        #expect(try wire.events(reply(end, task: "old")).isEmpty)
        #expect(try wire.events(reply(end)) == [.finished])
    }

    @Test func distinguishesReadinessAndVoiceActivityFromMissingEvents() throws {
        let wire = VoiceWire(service: .lifeLog("session"), language: "en-US", account: "a")
        #expect(try wire.events(reply(Data([8, 3]))) == [.ready])
        // Response 2 wraps an event in field 3. An omitted subject means voice activity.
        #expect(try wire.events(reply(Data([8, 2, 26, 2, 32, 1]))).isEmpty)
        #expect(try wire.events(reply(Data([8, 2, 26, 0]))).isEmpty)
        #expect(throws: VoiceFailure.badReply) { try wire.events(reply(Data([8, 2]))) }
        #expect(throws: VoiceFailure.badReply) { try wire.events(reply(Data([24, 1]))) }
    }

    @Test func usesCompletePacketsAndLeastSignificantMaskBits() throws {
        let message = Message(
            type: 163, text: #"{"frameCount":3,"vpuMask":1,"vadMask":2,"taskId":"current"}"#,
            data: opusSilence + opusSilence + Data(count: 20))
        let audio = try LifeLogAudio(message)
        #expect(audio.task == "current")
        #expect(audio.frames.map(\.bytes) == [opusSilence, opusSilence])
        #expect(
            audio.frames.map(\.activity) == [
                VoiceActivity(vpu: true, vad: false), VoiceActivity(vpu: false, vad: true),
            ])
        let largest = Message(type: 163, text: #"{"mode":1}"#, data: Data(count: 32 * 240))
        #expect(try LifeLogAudio(largest).frames.count == 31)
        let short = Message(type: 163, text: #"{"frameCount":1}"#, data: Data(count: 239))
        #expect(throws: WireError.self) { try LifeLogAudio(short) }
    }

    @Test func legacyAudioIsASinglePacketAndCachedAudioIsNeverLive() throws {
        let body = Data(count: 300)
        let old = Message(type: 163, text: #"{"vpu":1,"vad":0}"#, data: body)
        let frames = try LifeLogAudio(old).frames
        #expect(frames.count == 1 && frames.first?.bytes == body)
        #expect(frames.first?.activity == VoiceActivity(vpu: true, vad: false))
        let plain = try LifeLogAudio(Message(type: 3, data: body))
        #expect(plain.frames.count == 1 && plain.frames.first?.activity == nil)
        #expect(throws: WireError.self) { try LifeLogAudio(Message(type: 164, data: body)) }
    }

    @Test func guideSwitchAndResultUseTheirOwnValues() throws {
        #expect(try LifeLogWire.guide().object().nested("payload")?["value"] as? Int == 1)
        let start = try LifeLogWire.change(true, delay: 5)
        #expect(start.type == 20)
        let payload = try #require(try start.object().nested("payload"))
        #expect(payload["mode"] as? Int == 0)
        #expect(try payload.nested("data")?["delay"] as? Int == 5)
        #expect(try LifeLogWire.change(false, delay: 1).object().nested("payload")?["data"] as? String == "")
        #expect(throws: WireError.self) { try LifeLogWire.change(true, delay: 61) }
        #expect(try LifeLogWire.start("session").object()["idleTimeoutSec"] as? Int == 300)
        #expect(try LifeLogWire.stop(started: true).object()["rc"] as? Int == 1)
        #expect(try LifeLogWire.stop(started: false).object()["rc"] as? Int == 2)
    }

    @Test func lifeLogCarriesTaskIdentityAndUsesOppositeVpuVadValueMappings() throws {
        let wire = VoiceWire(service: .lifeLog("task"), language: "ja-JP", account: "a")
        let start = try Protobuf(wire.config())
        #expect(try start.unsigned(1, as: UInt32.self) == 9)
        #expect(try start.text(3) == "task" && start.text(4) == "AW_C00000")
        let body = try Protobuf(start.bytes(7))
        #expect(try body.unsigned(1, as: UInt32.self) == 1)
        let settings = try Protobuf(body.bytes(2))
        #expect(try settings.text(1) == "ja-JP")
        #expect(try settings.unsigned(2, as: UInt32.self) == 1)
        #expect(try settings.unsigned(3, as: UInt32.self) == 16_000)
        #expect(try settings.text(5) == start.text(3))
        #expect(try settings.unsigned(6, as: UInt32.self) == 300)
        let channels = try settings.messages(4)
        #expect(channels.count == 1)
        let channel = try #require(channels.first)
        #expect(try channel.text(1) == "guest")
        #expect(try channel.fieldCount == 2 && channel.unsigned(2, as: UInt32.self) == 0)
        for selected in [true, false] {
            let bytes = wire.audio(opusSilence, index: 1, activity: .init(vpu: selected, vad: selected))
            let packet = try Protobuf(Protobuf(bytes).bytes(7))
            #expect(try packet.unsigned(1, as: UInt32.self) == 2)
            let frame = try Protobuf(packet.bytes(3))
            #expect(try frame.bytes(1) == opusSilence)
            #expect(try frame.unsigned(3, as: UInt32.self) == (selected ? 1 : 2))
            #expect(try frame.unsigned(4, as: UInt32.self) == (selected ? 2 : 1))
        }
        let close = try #require(wire.finish())
        #expect(try Protobuf(Protobuf(close).bytes(7)).unsigned(1, as: UInt32.self) == 3)
    }
}

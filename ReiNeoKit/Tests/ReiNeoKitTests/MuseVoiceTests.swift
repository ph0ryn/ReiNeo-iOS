import Foundation
import Testing

@testable import ReiNeoKit

struct MuseVoiceTests {
    @Test func streamOnlyReleasesContiguousFramesAndRequiresTheExactTotal() throws {
        var frames = MuseAudioWindow(legacy: false)
        #expect(try frames.add(0, Data([0])) == [Data([0])])
        #expect(try frames.add(2, Data([2])).isEmpty)
        #expect(throws: MuseVoiceStatus.invalid) { try frames.finish(total: 2) }
        #expect(throws: MuseVoiceStatus.invalid) { try frames.add(2, Data([2])) }
        #expect(throws: MuseVoiceStatus.invalid) { try frames.add(129, Data([1])) }
        #expect(try frames.add(1, Data([1])) == [Data([1]), Data([2])])
        #expect(throws: MuseVoiceStatus.invalid) { try frames.add(1, Data([1])) }
        #expect(throws: MuseVoiceStatus.tooLong) { try frames.add(3000, Data([0])) }
        #expect(try frames.finish(total: 3).isEmpty)
    }

    @Test func compatibilityAudioIsHeldUntilAllFramesArrive() throws {
        var frames = MuseAudioWindow(legacy: true)
        for i: UInt32 in [0, 2, 1] { #expect(try frames.add(i, Data([UInt8(i)])).isEmpty) }
        #expect(throws: MuseVoiceStatus.invalid) { try frames.add(2, Data()) }
        #expect(throws: MuseVoiceStatus.tooLong) { try frames.add(600, Data()) }
        #expect(throws: MuseVoiceStatus.invalid) { try frames.finish(total: 4) }
        #expect(try frames.finish(total: 3) == [Data([0]), Data([1]), Data([2])])
        let packet = Muse.voice(3, 0, flag: 1, audio: Data(repeating: 4, count: 240))
        let encoded = try packet.encoded()
        #expect(try Muse(assistantVoice: encoded.dropFirst(3)) == packet)
        #expect(try Muse(assistantVoice: encoded) == packet)
        #expect(throws: WireError.malformed) { try Muse(assistantVoice: Data([9, 0, 0])) }
    }

    @Test func finalizationWaitsForAnUnstableTailAndAvoidsRepeatedPrefixes() throws {
        var text = MuseTranscript()
        try text.accept("Hello", final: true)
        #expect(text.settleDelay(legacy: false, updated: false) == .milliseconds(1500))
        try text.accept("Hello wo", final: false)
        try text.accept("Hello worl", final: false)
        #expect(text.settleDelay(legacy: false, updated: true) == nil)
        #expect(text.settleDelay(legacy: true, updated: false) == .milliseconds(1500))
        #expect(text.text == "Hello worl")
        try text.accept("Hello world", final: true)
        #expect(text.settleDelay(legacy: false, updated: true) == .milliseconds(400))
        try text.accept("!", final: true)
        #expect(text.text == "Hello world!")
        try text.accept("!", final: true)
        #expect(text.text == "Hello world!!")
    }

    @Test func responsesAreValidUTF8AndFitTheGlassesPacket() throws {
        let long = String(repeating: "日本語–🎧", count: 220)
        let parts = MuseVoiceStatus.ok.packets(17, text: long)
        #expect(parts.count > 1)
        var combined = ""
        for (index, packet) in parts.enumerated() {
            let bytes = try packet.encoded()
            #expect(bytes.count <= 1035)
            guard case .voiceText(17, 0, let part, let count, let segment) = try Muse(bytes) else {
                Issue.record("Bad recognition packet")
                return
            }
            #expect(part == index && count == parts.count)
            combined += segment
        }
        #expect(combined == long)
        #expect(MuseVoiceStatus.ok.packets(7, text: "…?") == [.voiceText(7, 11, part: 0, count: 1, text: "")])
        #expect(
            MuseVoiceStatus.timeout.packets(18, text: "Don't send") == [
                .voiceText(18, 1, part: 0, count: 1, text: "")
            ])
    }

    @Test func theLargestTranscriptFitsIn65FragmentsAndRejectsAnotherByte() throws {
        var transcript = MuseTranscript()
        try transcript.accept(String(repeating: "駅", count: 21845), final: true)
        #expect(transcript.text.utf8.count == 65535)
        let parts = MuseVoiceStatus.ok.packets(7, text: transcript.text)
        #expect(parts.count == 65)
        #expect(parts.last == .voiceText(7, 0, part: 64, count: 65, text: String(repeating: "駅", count: 21)))
        #expect(throws: MuseVoiceStatus.tooLong) { try transcript.accept("a", final: true) }
    }

    @Test func rejectsInvalidTextPartNumbersAndCounts() throws {
        let zero = Muse.voiceText(1, 0, part: 0, count: 0, text: "one")
        let extra = Muse.voiceText(1, 0, part: 2, count: 2, text: "two")
        #expect(throws: WireError.malformed) { try zero.encoded() }
        #expect(throws: WireError.malformed) { try extra.encoded() }
        #expect(throws: WireError.malformed) { try Muse(Data([15, 9, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0])) }
    }

    @Test func voiceTransportFailuresAreNotInvalidAudio() {
        #expect(MuseVoiceStatus(POSIXError(.ECONNRESET)) == .network)
        #expect(MuseVoiceStatus(URLError(.timedOut)) == .timeout)
        #expect(MuseVoiceStatus(VoiceFailure.badReply) == .service)
    }
}

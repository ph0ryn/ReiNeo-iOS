import Foundation
import Testing

@testable import ReiNeoKit

extension GlassesRuntime {
    func simulateVoiceLanguageRestore(_ language: String?) {
        restoringAccount = language == nil
        state.account.voiceOverride = language
        drainWakes()
    }
}

struct WakeTests {
    private let speech = SpeechRuntimeTests()
    private let support = CapabilityPacket.response("OK", ["small.aisubtitle.segment": "1.4.0.1"])
    private let recall = CapabilityPacket.response("OK", ["small.recall.main": "1.0.0.0"])

    private func begin(
        signedIn: Bool = true, defaults: sending UserDefaults = .standard
    ) async throws -> ConnectedGlasses {
        let g = ConnectedGlasses(runtime: GlassesRuntime(voice: speech.service.client, defaults: defaults))
        if signedIn { await g.runtime.configureSpeechFixture(history: speech.folder) }
        try await g.open()
        return g
    }

    @Test func restoredRewindWaitsForTheSameGlassesAndOrdersItsBufferedPackets() async throws {
        let g = try await begin()
        let wire = RewindTests()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        try await g.receive(29, wire.packet(1, [2], end: true).encoded, on: .mfi)
        try await g.authenticate()
        try await g.receive(29, wire.packet(0, [1]).encoded, on: .mfi)
        try await g.receive(29, wire.packet(0, [1]).encoded, on: .mfi)
        #expect(await g.runtime.state.rewind.phase == .receiving)
        try await g.receive(6, recall.encoded())
        #expect(await speech.service.calls.isEmpty)
        try await g.receive(15, speech.settings.encoded)
        let call = try await speech.service.call(0)
        #expect(call.plan == .rewind(language: "ja-JP", task: "r"))
        var samples = call.feed.makeAsyncIterator()
        #expect(try await samples.next()?.bytes == Data([1]))
        #expect(try await samples.next()?.bytes == Data([2]))
        #expect(try await samples.next() == nil)
        await call.emit(.ready)
        await call.emit(.finished)
        #expect(await g.runtime.state.rewind.phase == .idle)
    }

    @Test func aRewindBurstDuringAuthenticationDoesNotDisplaceStartupReportsOrDisconnectBLE() async throws {
        let g = try await begin()
        let wire = RewindTests()
        try await g.receive(6, recall.encoded())
        for number in 0..<160 {
            try await g.receive(29, wire.packet(number, [UInt8(number)], end: number == 159).encoded)
        }
        try await g.receive(15, speech.settings.encoded)
        #expect(await speech.service.calls.isEmpty)
        try await g.authenticate()
        let call = try await speech.service.call(0)
        var samples = call.feed.makeAsyncIterator()
        for number in 0..<160 {
            try #require(try await samples.next()?.bytes == Data([UInt8(number)]))
        }
        #expect(try await samples.next() == nil)
        await call.emit(.ready)
        await call.emit(.finished)
        #expect(await g.runtime.state.rewind.phase == .idle)
        #expect(await g.runtime.state.connection.ready)
    }

    @Test(arguments: [1, 4096])
    func tooMuchEarlyRewindAudioIsRejectedAsOneClipWithoutLosingSettings(packetSize: Int) async throws {
        let wire = RewindTests()
        let count = packetSize == 1 ? 1025 : 513
        let bytes = Array(repeating: UInt8(7), count: packetSize)
        let burst = try (0..<count).map { number in
            let packet = try wire.packet(number, bytes, end: number == count - 1)
            return try Frame(number: UInt16(number), bus: 29, payload: packet.encoded).encode()
        }
        var g = try await begin()
        g.inputTime = .now
        try await g.receive(6, recall.encoded())
        try await g.receive(15, speech.settings.encoded)
        for frame in burst { await g.input(.bytes(.ble, frame)) }
        #expect(try await g.frames(on: 29).isEmpty)
        try await g.authenticate()
        g.inputTime = nil
        #expect(await g.runtime.state.info.supportsRewind)
        #expect(await g.runtime.state.rewind.phase == .idle)
        #expect(await g.runtime.state.rewind.issue != nil)
        #expect(try await g.messages(on: 29) == [RewindFailure.overflow.message("r")])
        try await g.receive(29, wire.packet(0, [9], end: true).encoded)
        #expect(await speech.service.calls.isEmpty)
        try await g.receive(29, wire.packet(0, [8], id: "next", end: true).encoded)
        let next = try await speech.service.call(0)
        #expect(next.plan == .rewind(language: "ja-JP", task: "next"))
        await g.runtime.stopRewind()
    }

    @Test(arguments: [Link.ble, .mfi])
    func queuedVerificationCannotReviveAnExpiredReport(_ link: Link) async throws {
        var g = try await begin()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        g.inputTime = .now - .seconds(6)
        try await g.receive(6, recall.encoded(), on: link)
        try await g.authenticate()
        #expect(await !g.runtime.state.info.supportsRewind)
    }

    @Test func expiredCapabilitiesAreNotRestoredWithFreshSettings() async throws {
        var g = try await begin()
        let now = ContinuousClock.now
        g.inputTime = now - .seconds(5)
        try await g.receive(6, recall.encoded())
        g.inputTime = now
        try await g.receive(15, speech.settings.encoded)
        try await g.authenticate()
        #expect(await !g.runtime.state.info.supportsRewind)
        #expect(await g.runtime.state.info.model != nil)
    }

    @Test(arguments: ["signedOut", "micOff", "lost"])
    func earlyRewindRequiresAnAccountMicrophoneAndOriginalConnection(_ condition: String) async throws {
        let g = try await begin(signedIn: condition != "signedOut")
        let wire = RewindTests()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        for number in 0..<160 {
            try await g.receive(29, wire.packet(number, [1], end: number == 159).encoded, on: .mfi)
        }
        if condition == "lost" { await g.runtime.handle(.accessory(g.id, .disconnected)) }
        try await g.authenticate()
        let disabled = Message(type: 4, text: #"{"generalSettings":{"privacyConfig":{"mic_switch":0}}}"#)
        try await g.receive(15, (condition == "micOff" ? disabled : speech.settings).encoded)
        try await g.receive(6, recall.encoded())
        #expect(await speech.service.calls.isEmpty)
        #expect(await g.runtime.state.rewind.phase == .idle)
        let replies = try await g.messages(on: 29, link: .mfi)
        if condition == "lost" {
            #expect(replies.isEmpty)
            try await g.receive(29, wire.packet(0, [8], end: true).encoded)
            let replacement = try await speech.service.call(0)
            var samples = replacement.feed.makeAsyncIterator()
            #expect(try await samples.next()?.bytes == Data([8]))
            #expect(try await samples.next() == nil)
            await g.runtime.stopRewind()
        } else {
            #expect(try replies == [RewindFailure.unavailable.message("r")])
        }
    }

    @Test func rewindCanWaitForAccountRestoreIndependentlyOfTheDeviceReports() async throws {
        let g = try await begin()
        await g.runtime.simulateVoiceLanguageRestore(nil)
        try await g.authenticate()
        try await g.receive(15, speech.settings.encoded)
        try await g.receive(6, recall.encoded())
        try await g.receive(29, RewindTests().packet(0, [3], end: true).encoded)
        #expect(await g.runtime.state.rewind.phase == .receiving)
        #expect(await speech.service.calls.isEmpty)
        await g.runtime.simulateVoiceLanguageRestore("en-US")
        let call = try await speech.service.call(0)
        #expect(call.plan == .rewind(language: "en-US", task: "r"))
        #expect(await g.runtime.state.rewind.phase == .connecting)
        await g.runtime.stopRewind()
    }

    @Test(arguments: ["expired", "stop", "exit", "unsupported", "disconnected"])
    func aCanceledOrIneligibleRewindNeverStartsWhenReportsArrive(_ reason: String) async throws {
        let g = try await begin()
        try await g.authenticate()
        let packet = try RewindTests().packet(0, [1], end: true)
        try await g.receive(29, packet.encoded)
        #expect(await g.runtime.state.rewind.phase == .receiving)
        switch reason {
        case "expired": await g.runtime.drainWakes(now: .now.advanced(by: .seconds(6)))
        case "stop": await g.runtime.stopRewind()
        case "exit": try await g.receive(29, Message(type: 4, text: #"{"id":"r"}"#).encoded)
        case "unsupported": try await g.receive(6, support.encoded())
        case "disconnected": await g.runtime.handle(.closed(g.id, "Disconnected"))
        default: Issue.record("Unknown scenario")
        }
        #expect(await g.runtime.state.rewind.phase == .idle)
        try await g.receive(15, speech.settings.encoded)
        try await g.receive(6, recall.encoded())
        try await g.receive(29, packet.encoded)
        #expect(await g.runtime.state.rewind.phase == .idle)
        #expect(await speech.service.calls.isEmpty)
    }

    @Test func expiredStartsAreNeverReplayedAfterALongSuspension() async throws {
        let g = try await begin()
        try await g.authenticate()
        try await g.receive(19, speech.start.encoded)
        await g.runtime.drainWakes(now: .now.advanced(by: .seconds(12)))
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await speech.service.calls.isEmpty)
    }

    @Test func anUnrelatedCapabilityUpdateIsNotTheFullStartupReport() async throws {
        let g = try await begin()
        try await g.authenticate()
        try await g.receive(19, speech.start.encoded)
        try await g.receive(6, CapabilityPacket.update(["small.recall.main": "1.0.0.0"]).encoded())
        try await g.receive(15, speech.settings.encoded)
        try await g.receive(6, support.encoded())
        #expect(await g.runtime.state.speech.translation?.id == "s")
        await g.runtime.stopTranslation()
    }

    @Test func aRestoredMFiStartWaitsForPeerProofThenSettingsAndCapabilitiesInEitherOrder() async throws {
        let g = try await begin()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        try await g.receive(19, speech.start.encoded, on: .mfi)
        try await g.authenticate()
        #expect(await g.runtime.state.speech.issue == nil)
        #expect(await g.runtime.state.speech.translation == nil)
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.translation == nil)
        try await g.receive(6, support.encoded())
        #expect(await g.runtime.state.speech.translation?.id == "s")
        let call = try await speech.service.call(0)
        await call.emit(.ready)
        #expect(await g.runtime.state.speech.translation?.phase == .live)
        await g.runtime.stopTranslation()
    }

    @Test(arguments: [true, false])
    func pendingWakeDeadlineIncludesTimeInTransportAndAuthentication(beforeAuthentication: Bool) async throws {
        var g = try await begin()
        if !beforeAuthentication { try await g.authenticate() }
        let arrival = ContinuousClock.now - .seconds(3)
        g.inputTime = arrival
        try await g.receive(13, speech.solo.encoded)
        g.inputTime = nil
        if beforeAuthentication { try await g.authenticate() }
        #expect(await g.runtime.wakes.first?.deadline == arrival + .seconds(5))
        await g.runtime.drainWakes(now: arrival + .seconds(5))
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.assistant == nil)
    }

    @Test(arguments: [Link.ble, .mfi])
    func expiredTransportEventsCannotStartAudioEvenWithReportsReady(_ link: Link) async throws {
        var g = try await begin()
        try await g.authenticate()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        g.inputTime = .now - .seconds(5)
        try await g.receive(13, speech.solo.encoded, on: link)
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await speech.service.calls.isEmpty)
        #expect(await g.runtime.wakes.isEmpty)
    }

    @Test func earlyStandaloneAssistantDoesNotDependOnTheCapabilityList() async throws {
        let g = try await begin()
        try await g.authenticate()
        try await g.receive(13, speech.solo.encoded)
        #expect(await g.runtime.state.speech.assistant == nil)
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.assistant?.phase == .connecting)
        await g.runtime.stopAssistant()
    }

    @Test func lifeLogWaitsForSettingsAndVoiceLanguageAfterReconnecting() async throws {
        let g = try await begin()
        await g.runtime.simulateVoiceLanguageRestore(nil)
        try await g.authenticate()
        try await g.receive(13, Message(type: 161).encoded)
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        #expect(await speech.service.calls.isEmpty)
        await g.runtime.simulateVoiceLanguageRestore("en-US")
        #expect(await g.runtime.state.lifeLog.phase == .connecting)
        await g.runtime.stopLifeLog()
    }

    @Test(arguments: [true, false])
    func turningLifeLogBackOnRequiresAFreshStart(requestBeforeSwitchOff: Bool) async throws {
        let suite = "ReiNeoTests.Wake." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let g = try await begin(defaults: #require(UserDefaults(suiteName: suite)))
        try await g.authenticate()
        if requestBeforeSwitchOff { try await g.receive(13, Message(type: 161).encoded) }
        try await g.receive(15, Message.command(21, "life_log_switch", value: 0).encoded)
        if !requestBeforeSwitchOff { try await g.receive(13, Message(type: 161).encoded) }
        try await g.receive(15, Message.command(21, "life_log_switch", value: 1).encoded)
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        #expect(await speech.service.calls.isEmpty)
        try await g.receive(13, Message(type: 161).encoded)
        #expect(await g.runtime.state.lifeLog.phase == .connecting)
        await g.runtime.stopLifeLog()
    }

    @Test(arguments: [true, false])
    func anEarlyLifeLogRequestIsDeclinedWhenTheMicrophoneIsOff(restoringLanguage: Bool) async throws {
        let g = try await begin()
        if restoringLanguage { await g.runtime.simulateVoiceLanguageRestore(nil) }
        try await g.authenticate()
        try await g.receive(13, Message(type: 161).encoded)
        let disabled = Message(
            type: 4, text: #"{"generalSettings":{"productModel":"RayNeo iO","privacyConfig":{"mic_switch":0}}}"#)
        try await g.receive(15, disabled.encoded)
        #expect(try await g.messages(on: 13) == [LifeLogWire.stop(started: false)])
        try await g.receive(15, speech.settings.encoded)
        if restoringLanguage { await g.runtime.simulateVoiceLanguageRestore("ja-JP") }
        #expect(await g.runtime.state.lifeLog.phase == .idle)
        #expect(await speech.service.calls.isEmpty)
    }

    @Test func aStopWhileRestoringPreventsAStartEvenIfSettingsArriveLater() async throws {
        let g = try await begin()
        try await g.authenticate()
        try await g.receive(19, speech.start.encoded)
        try await g.receive(13, speech.solo.encoded)
        try await g.receive(19, CaptionWire.control("s", reason: 1).encoded)
        try await g.receive(13, Message(type: 8).encoded)
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.assistant == nil)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await speech.service.calls.isEmpty)
    }

    @Test(arguments: [true, false])
    func aRepeatedWakeCanFinishOnBLEWhenMFiDropsDuringSetup(needsAck: Bool) async throws {
        let g = try await begin()
        try await g.authenticate()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        let request = Frame(number: 77, bus: 19, payload: speech.start.encoded, needsAck: needsAck)
        let bytes = try request.encode()
        await g.runtime.handle(.input(g.id, .bytes(.mfi, bytes)))
        let deadline = try #require(await g.runtime.wakes.first?.deadline)
        await g.runtime.handle(.input(g.id, .bytes(.ble, bytes)))
        #expect(await g.runtime.wakes.count == 1)
        #expect(await g.runtime.wakes.first?.deadline == deadline)
        #expect(await speech.service.calls.isEmpty)
        await g.runtime.handle(.accessory(g.id, .disconnected))
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        try #require(await g.runtime.state.speech.translation?.id == "s")
        let call = try await speech.service.call(0)
        await call.emit(.ready)
        #expect(try await g.messages(on: 19).filter { $0.type == 2 }.count == 1)
        await g.runtime.handle(.input(g.id, .bytes(.ble, bytes)))
        #expect(await speech.service.calls.count == 1)
        await g.runtime.stopTranslation()
    }

    @Test(arguments: [true, false])
    func aBLECopyArrivingAfterMFiLossCanCompleteThePendingStart(needsAck: Bool) async throws {
        let g = try await begin()
        try await g.authenticate()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        let bytes = try Frame(number: 79, bus: 19, payload: speech.start.encoded, needsAck: needsAck).encode()
        await g.runtime.handle(.input(g.id, .bytes(.mfi, bytes)))
        await g.runtime.handle(.accessory(g.id, .disconnected))
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await speech.service.calls.isEmpty)
        await g.runtime.handle(.input(g.id, .bytes(.ble, bytes)))
        try #require(await g.runtime.state.speech.translation?.id == "s")
        let call = try await speech.service.call(0)
        await call.emit(.ready)
        #expect(try await g.messages(on: 19).filter { $0.type == 2 }.count == 1)
        await g.runtime.handle(.input(g.id, .bytes(.ble, bytes)))
        #expect(await speech.service.calls.count == 1)
        await g.runtime.stopTranslation()
    }

    @Test(arguments: [true, false], [UInt16(80), 82])
    func theSecondLinkCannotExtendTheOriginalStartupWindow(needsAck: Bool, copyNumber: UInt16) async throws {
        let g = try await begin()
        try await g.authenticate()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        let bytes = try Frame(number: 80, bus: 19, payload: speech.start.encoded, needsAck: needsAck).encode()
        await g.runtime.handle(.input(g.id, .bytes(.mfi, bytes)))
        let deadline = try #require(await g.runtime.wakes.first?.deadline)
        await g.runtime.handle(.accessory(g.id, .disconnected))
        let copy = try Frame(
            number: copyNumber, bus: 19, payload: speech.start.encoded,
            needsAck: copyNumber == 80 ? needsAck : !needsAck
        )
        .encode()
        await g.runtime.handle(.input(g.id, .bytes(.ble, copy)))
        #expect(await g.runtime.wakes.first?.deadline == deadline)
        await g.runtime.drainWakes(now: deadline)
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await speech.service.calls.isEmpty)
    }

    @Test(arguments: ["stopped", "expired", "reconnected"])
    func mfiRecoveryAloneCannotReviveADiscardedWake(_ event: String) async throws {
        let g = try await begin()
        try await g.authenticate()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        let bytes = try Frame(number: 81, bus: 19, payload: speech.start.encoded, needsAck: true).encode()
        await g.runtime.handle(.input(g.id, .bytes(.mfi, bytes)))
        await g.runtime.handle(.accessory(g.id, .disconnected))
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        switch event {
        case "stopped": try await g.receive(19, CaptionWire.control("s", reason: 1).encoded)
        case "expired": await g.runtime.drainWakes(now: .now.advanced(by: .seconds(6)))
        default: break
        }
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        if event != "reconnected" { await g.runtime.handle(.input(g.id, .bytes(.ble, bytes))) }
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await speech.service.calls.isEmpty)
    }

    @Test func differentRequestsCannotTakeOverAnotherLinksPendingStart() async throws {
        let g = try await begin()
        try await g.authenticate()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        try await g.receive(19, speech.start.encoded, on: .mfi)
        let changed = Message(type: 1, text: #"{"sid":"s","trigger":2,"mode":2}"#)
        try await g.receive(19, changed.encoded)
        await g.runtime.handle(.accessory(g.id, .disconnected))
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.translation == nil)
        #expect(await speech.service.calls.isEmpty)
    }

    @Test func lossOfOneLinkDropsOnlyItsPendingStartsAndStaleAudioIsNeverForwarded() async throws {
        let g = try await begin()
        try await g.authenticate()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        try await g.receive(19, speech.start.encoded)
        try await g.receive(19, speech.sample(1))
        try await g.receive(13, speech.solo.encoded, on: .mfi)
        await g.runtime.handle(.accessory(g.id, .disconnected))
        try await g.receive(6, support.encoded())
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.speech.translation?.phase == .connecting)
        #expect(await g.runtime.state.speech.assistant == nil)
        let run = try await speech.service.call(0)
        await run.emit(.ready)
        try await g.receive(19, speech.sample(2))
        var reader = run.feed.makeAsyncIterator()
        #expect(try await reader.next()?.bytes == Data([2]))
        await g.runtime.stopTranslation()
    }

    @Test(arguments: ["current", "tagged", "otherLink", "malformed"])
    func onlyAnUntaggedStopCanCancelAPendingLifeLogWake(kind: String) async throws {
        let g = try await begin()
        try await g.authenticate()
        await g.runtime.handle(.accessory(g.id, .connected("fixture")))
        try await g.receive(13, Message(type: 161).encoded)
        let stop = switch kind {
        case "tagged": #"{"taskId":"old","rc":1}"#
        case "malformed": #"{"rc":true}"#
        default: #"{"rc":1}"#
        }
        try await g.receive(13, Message(type: 165, text: stop).encoded, on: kind == "otherLink" ? .mfi : .ble)
        try await g.receive(15, speech.settings.encoded)
        #expect(await g.runtime.state.lifeLog.phase == (kind == "current" ? .idle : .connecting))
        await g.runtime.stopLifeLog()
    }
}

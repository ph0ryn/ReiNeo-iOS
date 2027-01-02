import Foundation
import Testing

@testable import ReiNeoKit

private extension GlassesRuntime {
    var deliveryDeadline: ContinuousClock.Instant? { deliveryCheck.end }
}

struct InitialSyncTests {
    let g = ConnectedGlasses()
    let status = Message(type: 1, text: """
        {"generalStatus":{"battery":91,"brightness":5,"automaticBrightness":true,"isCharging":false,
        "micStatus":false,"focusMode":{"enable":0,"enableGlassClose":1,"policy":{
        "auto":0,"begin":"11:00","end":"13:00","weekday":[1,4]}}}}
        """)
    let settings = Message(type: 4, text: """
        {"generalSettings":{"productModel":"RayNeo iO","firmwareVersion":"1.0.8.0",
        "autoLockTime":15,"language":"en-US","supportedLanguages":["en-US","ja-JP"],
        "displayConfig":{"distance":2,"height":1},"crownConfig":{"direction":1,"double":0,"longPress":7},
        "wakeupConfig":{"headupDegree":20,"headupSwitch":1,"crownSwitch":0},
        "privacyConfig":{"led_auto_light":1,"led_light":1,"log_switch":0,"mic_switch":1},
        "storageTotal":1000,"storageUsed":100,"headGestures":{"enabled":1,"mode":2},
        "voiceAssistantConfig":{"enabled":1,"voiceWakeup":"0","wakeupWord":1,"language":"en-US"}}}
        """)
    let apps = Message(type: 100, text: #"{"cmd":"sync_apps","payload":{"data":{"apps":[]}}}"#)

    @Test(arguments: [true, false])
    func missingAccessoryIsRecheckedAfterBLEReportsOrABoundedWait(reportsArrive: Bool) async throws {
        try await g.open()
        await g.runtime.handle(.accessory(g.id, .notFound))
        _ = try await g.frames(on: 15)
        try await g.authenticate()

        func accessoryChecks() async -> Int {
            await g.runtime.request(.stopScan)
            var count = 0
            for await command in g.runtime.output {
                if case .stopScan = command { break }
                if case .monitorAccessory(g.id, _, _) = command { count += 1 }
            }
            return count
        }

        #expect(await accessoryChecks() == 0)
        if reportsArrive {
            try await g.receive(15, status.encoded)
            try await g.receive(15, settings.encoded)
            try await g.receive(15, apps.encoded)
            try await g.receive(6, CapabilityPacket.response("OK", [:]).encoded())
        } else {
            try await Task.sleep(for: .seconds(1))
        }
        #expect(await accessoryChecks() == 1)
    }

    @Test func verifiedMFiRecoversMissingStatusWithoutWaitingForTheNextRetry() async throws {
        try await g.connect()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(15, settings.encoded)
        try await g.receive(15, apps.encoded)
        _ = try await g.messages(on: 15)

        let capabilities = try CapabilityPacket.response("OK", [:]).encoded()
        try await g.receive(6, capabilities, on: .mfi)
        #expect(try await g.messages(on: 15).map(\.type) == [1])
        try await g.receive(6, capabilities, on: .mfi)
        #expect(try await g.messages(on: 15).isEmpty)
        try await g.receive(15, status.encoded, on: .mfi)
        #expect(await g.runtime.state.info.battery == 91)
    }

    @Test(arguments: [false, true])
    func lateMFiVerificationRecoversMissingReportsOnce(interrupted: Bool) async throws {
        try await g.connect()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        let capabilities = try CapabilityPacket.response("OK", [:]).encoded()
        if interrupted {
            try await g.receive(6, capabilities, on: .mfi)
            await g.runtime.handle(.accessory(g.id, .notFound))
        }
        await g.runtime.initialSync?.value
        if interrupted { await g.runtime.handle(.accessory(g.id, .connected("test"))) }
        _ = try await g.messages(on: 15)

        try await g.receive(15, Data([0xff]), on: .mfi)
        #expect(try await g.messages(on: 15).isEmpty)
        try await g.receive(6, capabilities, on: .mfi)
        #expect(try await g.messages(on: 15).map(\.type) == [1, 4, 99])
        try await g.receive(6, capabilities, on: .mfi)
        #expect(try await g.messages(on: 15).isEmpty)

        try await g.receive(15, status.encoded, on: .mfi)
        #expect(await g.runtime.state.info.battery == 91)
    }

    @Test func statusWithoutBatteryStillNeedsAReading() async throws {
        try await g.connect()
        _ = try await g.messages(on: 15)
        try await g.receive(15, Message(type: 1, text: #"{"generalStatus":{"brightness":5}}"#).encoded)
        try await g.receive(15, settings.encoded)
        try await g.receive(15, apps.encoded)
        try await g.receive(6, CapabilityPacket.response("OK", [:]).encoded())
        await g.runtime.initialSync?.value
        #expect(try await g.messages(on: 15).map(\.type) == [1, 1])
        try await g.receive(15, Message.command(3, "battery_change", value: 0).encoded)
        #expect(await g.runtime.state.info.battery == 0)
    }

    @Test func unansweredBatteryReadEndsAndRefreshAcceptsALateReading() async throws {
        try await g.connect()
        await g.runtime.initialSync?.value
        #expect(await g.runtime.state.readingBattery)
        await g.runtime.expireBatteryRead(g.id)
        #expect(await !g.runtime.state.readingBattery)
        #expect(await g.runtime.state.info.battery == nil)
        #expect(await g.runtime.state.connection.ready)

        await g.runtime.refresh()
        #expect(await g.runtime.state.readingBattery)
        try await g.receive(15, status.encoded)
        #expect(await !g.runtime.state.readingBattery)
        #expect(await g.runtime.state.info.battery == 91)
    }

    @Test func completeEarlyReportsOnBothLinksNeedNoQueriesOrRetry() async throws {
        try await g.open()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        try await g.receive(15, status.encoded, on: .mfi)
        try await g.receive(15, Message.command(3, "battery_change", value: 50).encoded)
        try await g.receive(15, settings.encoded)
        try await g.receive(15, apps.encoded)
        try await g.receive(6, CapabilityPacket.response("OK", [:]).encoded(), on: .mfi)
        try await g.authenticate()
        #expect(await g.runtime.state.info.battery == 50)
        #expect(await g.runtime.state.mfiVerified)
        #expect(await g.runtime.initialSync == nil)
        await g.runtime.request(.stopScan)
        for await command in g.runtime.output {
            if case .stopScan = command { break }
            guard case .write(_, _, let bytes, _) = command else { continue }
            var decoder = FrameDecoder()
            let frame = try #require(try decoder.append(bytes).first?.get())
            #expect(frame.bus != 6 && frame.bus != 15)
        }
        await g.runtime.refresh()
        #expect(try await g.messages(on: 15).map(\.type) == [1, 4, 99])
    }

    @Test func partialReportsStillNeedQueriesAndValidEmptyInventoryEndsRetry() async throws {
        try await g.open()
        try await g.receive(15, Message(type: 1, text: #"{"generalStatus":{"battery":30}}"#).encoded)
        try await g.receive(15, Message(type: 4, text: #"{"generalSettings":{"language":"ja"}}"#).encoded)
        try await g.receive(15, Message(type: 100, text: #"{"cmd":"other"}"#).encoded)
        try await g.receive(6, CapabilityPacket.update(["app.test.main": "1.0.0.0"]).encoded())
        try await g.authenticate()
        #expect(await g.runtime.state.delivery.pending == 5)
        #expect(try await g.messages(on: 15).map(\.type) == [1, 4, 99])
        try await g.receive(15, status.encoded)
        try await g.receive(15, settings.encoded)
        try await g.receive(6, CapabilityPacket.response("OK", [:]).encoded())
        let retry = try #require(await g.runtime.initialSync)
        try await g.receive(15, apps.encoded)
        #expect(retry.isCancelled)
        #expect(await g.runtime.initialSync == nil)
    }

    @Test func missingPrivacyControlsStillRequireTheSettingsQuery() async throws {
        try await g.open()
        let partial = Message(type: 4, text: settings.text.replacingOccurrences(of: #""led_light":1,"#, with: ""))
        try await g.receive(15, partial.encoded)
        try await g.receive(15, status.encoded)
        try await g.receive(15, apps.encoded)
        try await g.authenticate()
        #expect(try await g.messages(on: 15).map(\.type) == [4])
    }

    @Test func deliveryCheckEndsWhenTheLastPendingFrameIsAcknowledged() async throws {
        try await g.connect()
        let due = try #require(await g.runtime.deliveryDeadline)
        await g.runtime.refresh()
        #expect(await g.runtime.deliveryDeadline == due)
        await g.runtime.request(.stopScan)
        for await command in g.runtime.output {
            if case .stopScan = command { break }
            guard case .write(_, _, let bytes, _) = command else { continue }
            var decoder = FrameDecoder()
            let frame = try #require(try decoder.append(bytes).first?.get())
            if let ack = frame.acknowledgment { await g.input(.bytes(.ble, try ack.encode())) }
        }
        #expect(await g.runtime.state.delivery.pending == 0)
        #expect(await g.runtime.deliveryDeadline == nil)
    }

    @Test func aLateAcknowledgmentCannotReplaceTheLatestConfirmedCapabilities() {
        var announcements = StartupCapabilities()
        let first = ["app.navigation.main": "1.0.0.0"]
        let second = ["app.muse.main": "1.0.0.0"]
        announcements.sent(1, values: first)
        announcements.sent(2, values: second)
        announcements.acknowledge(2)
        announcements.acknowledge(1)
        #expect(announcements.confirmed == second)
    }

    @Test(arguments: [true, false], [true, false])
    func delayedAnnouncementOnlySkipsAMatchingAcknowledgedUpdate(confirmed: Bool, changed: Bool) async throws {
        try await g.connect()
        _ = try await g.frames(on: 6)
        await g.runtime.announceCapabilities()
        let frame = try #require(try await g.frames(on: 6).first)
        if confirmed { await g.input(.bytes(.ble, try #require(frame.acknowledgment).encode())) }
        if changed { await g.runtime.configureSpeechFixture(history: .temporaryDirectory) }
        await g.runtime.capabilityAnnouncement?.value
        let delayed = try await g.frames(on: 6)
        #expect(delayed.count == (confirmed && !changed ? 0 : 1))
        try await g.receive(6, CapabilityPacket.queryBytes)
        let reply = try #require(try await g.frames(on: 6).first)
        let values = await g.runtime.appCapabilities
        #expect(try CapabilityPacket(reply.payload) == .response("OK", values))
        await g.runtime.announceCapabilities()
        #expect(try await g.frames(on: 6).count == 1)
    }
}

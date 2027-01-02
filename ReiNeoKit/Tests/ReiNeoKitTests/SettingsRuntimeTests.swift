import Foundation
import Testing

@testable import ReiNeoKit

struct SettingsRuntimeTests {
    let glasses = ConnectedGlasses()
    let samples = GlassesSettingsTests()

    @Test func aClockChangeOnlyReachesVerifiedGlassesAndUsesTheNewTimeZone() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_012)
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let taipei = try #require(TimeZone(identifier: "Asia/Taipei"))
        try await glasses.open()
        await glasses.runtime.updateClock(now, zone: tokyo)
        #expect(try await glasses.messages(on: 15).isEmpty)
        try await glasses.authenticate()
        _ = try await glasses.messages(on: 15)
        await glasses.runtime.updateClock(now, zone: tokyo)
        await glasses.runtime.updateClock(now, zone: tokyo)
        await glasses.runtime.updateClock(now, zone: taipei)
        let writes = try await glasses.messages(on: 15)
        #expect(writes == [try Message.clock(now, zone: tokyo), try Message.clock(now, zone: taipei)])
        await glasses.runtime.handle(.closed(glasses.id, "Offline"))
        await glasses.runtime.updateClock(now, zone: taipei)
        #expect(try await glasses.messages(on: 15).isEmpty)
    }

    @Test func daylightSavingAndExplicitRequestsOnBothLinksRefreshTheClock() async throws {
        try await glasses.connect()
        await glasses.runtime.handle(.accessory(glasses.id, .connected("Protocol")))
        _ = try await glasses.messages(on: 15)
        let la = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let winter = Date(timeIntervalSince1970: 1_800_000_012)
        let summer = winter.addingTimeInterval(180 * 86_400)
        for date in [winter, summer] { await glasses.runtime.updateClock(date, zone: la) }
        let replies = try await glasses.messages(on: 15)
        let offsets = try replies.map { reply in
            let clock = try #require(try reply.object().nested("payload")?.nested("data"))
            return clock.integer("offset")
        }
        #expect(offsets == [-28800, -25200])
        let request = try Message.command(6, "sync_time")
        for link: Link in [.mfi, .ble, .ble] {
            try await glasses.receive(15, request.encoded, on: link)
            let response = try await glasses.messages(on: 15, link: link)
            try #require(response.count == 1)
            #expect(try response[0].object()["cmd"] as? String == "sync_time")
        }
    }

    @Test func changingTheWakeWordNeverEnablesVoiceWakeAndRequiresItsOwnReply() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        let settings = Message(type: 4, text: #"{"generalSettings":{"language":"en-US"}}"#)
        let voice = try Message.command(
            17, "sync_ai_settings", data: #"{"ai_wakeup_word":2,"ai_voice_wakeup":0,"ai_lang":3}"#)
        try await glasses.receive(15, voice.encoded)
        try await glasses.receive(15, settings.encoded)
        #expect(await runtime.state.info.wakeWord == .rayNeo)
        _ = try await glasses.messages(on: 15)
        await runtime.change(.wakeWord(.xiaoLei))
        let writes = try await glasses.messages(on: 15).filter { $0.type == 16 }
        try #require(writes.count == 1)
        #expect(try writes[0].object()["cmd"] as? String == "set_ai_wakeup_word")
        let payload = try #require(try writes[0].object().nested("payload"))
        #expect(payload.integer("mode") == 1)
        #expect(payload.integer("value") == 0)
        #expect(payload["data"] as? String == "")
        let partial = try Message.command(17, "sync_ai_settings", data: #"{"ai_voice_wakeup":0}"#)
        try await glasses.receive(15, partial.encoded)
        #expect(await runtime.state.pendingChange == .wakeWord(.xiaoLei))
        #expect(await runtime.state.info.wakeWord == .rayNeo)
        let applied = try Message.command(17, "sync_ai_settings", data: #"{"ai_wakeup_word":1}"#)
        try await glasses.receive(15, applied.encoded)
        #expect(await runtime.state.pendingChange == nil)
        #expect(await runtime.state.info.wakeWord == .xiaoLei)
        #expect(await runtime.state.info.voiceWake == false)
        #expect(await runtime.state.info.voiceLanguage == "en-US")
    }

    @Test func independentAssistantSettingsSurviveGeneralRefreshButNotDisconnect() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        let general = Message(type: 4, text: #"{"generalSettings":{"language":"en-US"}}"#)
        let voice = try Message.command(
            17, "sync_ai_settings",
            data: #"{"ai_state":1,"ai_voice_wakeup":0,"ai_switch_state":0,"ai_lang":1}"#)
        try await glasses.receive(15, voice.encoded)
        try await glasses.receive(15, general.encoded)
        #expect(await runtime.state.info.assistantEnabled == true)
        #expect(await runtime.state.info.voiceWake == false)
        #expect(await runtime.state.info.voiceLanguage == "zh-CN")
        #expect(await runtime.state.info.language == "en-US")
        await runtime.handle(.closed(glasses.id, "Disconnected"))
        #expect(await runtime.state.info.voiceWake == nil)
        #expect(await runtime.state.info.assistantEnabled == nil)
        #expect(await runtime.state.info.voiceLanguage == nil)
    }

    @Test func aLanguageChangeNeedsItsOwnReadingEvenWhenTheOldValueMatches() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        let general = Message(type: 4, text: #"{"generalSettings":{"language":"ja-JP"}}"#)
        let voice = try Message.command(17, "sync_ai_settings", data: #"{"ai_lang":3,"ai_state":1}"#)
        try await glasses.receive(15, general.encoded)
        try await glasses.receive(15, voice.encoded)
        _ = try await glasses.messages(on: 15)
        await runtime.change(.voiceLanguage("en-US"))
        let writes = try await glasses.messages(on: 15).filter { $0.type == 16 }
        try #require(writes.count == 1)
        #expect(try writes[0].object().nested("payload")?.integer("mode") == 3)
        try await glasses.receive(15, general.encoded)
        let partial = try Message.command(17, "sync_ai_settings", data: #"{"ai_voice_wakeup":0}"#)
        try await glasses.receive(15, partial.encoded)
        #expect(await runtime.state.pendingChange == .voiceLanguage("en-US"))
        #expect(await runtime.state.info.voiceLanguage == "en-US")
        #expect(await runtime.state.info.assistantEnabled == true)
        try await glasses.receive(15, voice.encoded)
        #expect(await runtime.state.pendingChange == nil)
        #expect(await runtime.state.info.language == "ja-JP")
        #expect(await runtime.state.info.voiceWake == false)
    }

    @Test func onlyAnExplicitSwitchReadingConfirmsTheRequestedVoiceChange() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        try await glasses.receive(15, samples.settings.encoded)
        _ = try await glasses.messages(on: 15)
        await runtime.change(.voiceWake(true))
        let writes = try await glasses.messages(on: 15).filter { $0.type == 16 }
        try #require(writes.count == 1)
        #expect(try writes[0].object()["cmd"] as? String == "set_ai_voice_wakeup")
        let reply = Message(
            type: 17,
            text: #"{"cmd":"sync_ai_settings","payload":{"data":{"ai_state":1,"ai_voice_wakeup":1}}}"#)
        let unrelated = try Message.command(17, "another_setting", data: #"{"ai_voice_wakeup":1}"#)
        try await glasses.receive(15, unrelated.encoded)
        #expect(await runtime.state.pendingChange == .voiceWake(true))
        try await glasses.receive(15, reply.encoded)
        #expect(await runtime.state.info.voiceWake == true)
        #expect(await runtime.state.pendingChange == nil)
        let general = Message(type: 4, text: #"{"generalSettings":{}}"#)
        await runtime.change(.assistant(true))
        try await glasses.receive(15, general.encoded)
        try await glasses.receive(15, unrelated.encoded)
        #expect(await runtime.state.pendingChange == .assistant(true))
        try await glasses.receive(15, reply.encoded)
        #expect(await runtime.state.pendingChange == nil)
        #expect(await runtime.state.info.assistantEnabled == true)
    }

    @Test func aSwitchMustBeReportedToBeWritable() throws {
        var info = GlassesInfo()
        try info.apply(Message(type: 4, text: #"{"generalSettings":{}}"#))
        #expect(throws: DeviceChange.Issue.self) { try DeviceChange.voiceWake(true).message(for: info) }
        #expect(throws: DeviceChange.Issue.self) { try DeviceChange.assistant(true).message(for: info) }
        try info.apply(try .command(17, "sync_ai_settings", data: #"{"ai_state":"0","ai_voice_wakeup":2}"#))
        #expect(info.assistantEnabled == false)
        #expect(info.voiceWake == nil)
        #expect(throws: DeviceChange.Issue.self) { try DeviceChange.voiceWake(true).message(for: info) }
        let request = try DeviceChange.assistant(true).message(for: info)
        #expect(try request.object().nested("payload")?.integer("mode") == 1)
        #expect(try request.object().nested("payload")?.integer("value") == 0)
    }

    @Test(arguments: [
        DeviceChange.displayHeight(7), .displayDistance(0), .autoLock(30), .wakeAngle(71),
        .brightness(0, automatic: true),
    ])
    func invalidSettingsDoNotStartVerificationOrSendMessages(_ change: DeviceChange) async throws {
        try await glasses.connect()
        try await glasses.receive(15, samples.status.encoded)
        try await glasses.receive(15, samples.settings.encoded)
        _ = try await glasses.messages(on: 15)
        await glasses.runtime.change(change)
        #expect(await glasses.runtime.state.issue == DeviceChange.Issue.unsupported.errorDescription)
        #expect(await glasses.runtime.state.pendingChange == nil)
        #expect(try await glasses.messages(on: 15).isEmpty)
    }

    @Test(arguments: [DeviceChange.displayHeight(2), .displayDistance(3)])
    func aDisplayEditKeepsTheLatestOtherValueFromTheGlasses(_ change: DeviceChange) async throws {
        try await glasses.connect()
        try await glasses.receive(15, samples.settings.encoded)
        _ = try await glasses.messages(on: 15)
        await glasses.runtime.change(change)
        let display = change == .displayHeight(2) ? ["height": 1, "distance": 3] : ["height": 2, "distance": 2]
        let newest = try Message(type: 4, object: ["generalSettings": ["displayConfig": display]])
        try await glasses.receive(15, newest.encoded)
        let writes = try await glasses.messages(on: 15).filter { $0.type == 5 }
        try #require(writes.count == 1)
        let data = try #require(try writes[0].object().nested("payload")?.nested("data"))
        #expect(data.integer("height") == 2)
        #expect(data.integer("distance") == 3)
    }

    @Test func changingTheIndicatorCannotRestoreAPreviouslyEnabledMicrophone() async throws {
        try await glasses.connect()
        try await glasses.receive(15, samples.settings.encoded)
        _ = try await glasses.messages(on: 15)
        let edit = DeviceChange.indicator(4, automatic: false)
        await glasses.runtime.change(edit)
        let lookup = try await glasses.messages(on: 15)
        #expect(lookup.map(\.type) == [4])

        let micOff = Message(
            type: 4,
            text: """
                {"generalSettings":{"privacyConfig":{"led_auto_light":1,"led_light":1,"log_switch":1,
                "mic_switch":0,"future_setting":9}}}
                """)
        try await glasses.receive(15, micOff.encoded)
        let writes = try await glasses.messages(on: 15).filter { $0.type == 5 }
        try #require(writes.count == 1)
        let data = try #require(try writes[0].object().nested("payload")?.nested("data"))
        #expect(data.integer("mic_switch") == 0)
        #expect(data.integer("log_switch") == 1)
        #expect(data.integer("future_setting") == 9)
        #expect(data.integer("led_light") == 4)
        #expect(data.integer("led_auto_light") == 0)

        try await glasses.receive(15, micOff.encoded)
        #expect(await glasses.runtime.state.pendingChange == edit)
        #expect(try await glasses.messages(on: 15).allSatisfy { $0.type != 5 })
        let synced = try Message(type: 4, object: ["generalSettings": ["privacyConfig": data]])
        try await glasses.receive(15, synced.encoded)
        #expect(await glasses.runtime.state.pendingChange == nil)
    }

    @Test func partialCrownReportsCannotTriggerAWriteFromStaleValues() async throws {
        try await glasses.connect()
        try await glasses.receive(15, samples.settings.encoded)
        _ = try await glasses.messages(on: 15)
        await glasses.runtime.change(.doubleTap(3))
        let partial = Message(type: 4, text: #"{"generalSettings":{"crownConfig":{"double":0}}}"#)
        try await glasses.receive(15, partial.encoded)
        #expect(try await glasses.messages(on: 15).allSatisfy { $0.type != 5 })
        #expect(await glasses.runtime.state.pendingChange == nil)
        #expect(await glasses.runtime.state.issue != nil)
    }

    @Test func settingsWithBothWakeSpellingsOnlyUseTheSecondIfTheFirstIsNullOrMissing() throws {
        var info = GlassesInfo()
        let settings = Message(
            type: 4,
            text: """
                {"generalSettings":{"wakeupConfig":{"headupSwitch":0,"headup_switch":1,
                "headupDegree":null,"headup_degree":15,"crownSwitch":null,"crown_switch":6}}}
                """)
        try info.apply(settings)
        #expect(info.raiseToWake == false)
        #expect(info.wakeAngle == 15)
        #expect(info.crownWake == 6)
        let delta = try Message.command(
            6, "wakeup_config",
            data: """
                {"headupSwitch":2,"headup_switch":1,"headupDegree":false,"crownSwitch":0,"crown_switch":2}
                """)
        try info.apply(delta)
        #expect(info.raiseToWake == nil)
        #expect(info.wakeAngle == nil)
        #expect(info.crownWake == 0)
    }

    @Test func malformedNumbersCannotConfirmAChangeOrDamageThePreviousReading() async throws {
        try await glasses.connect()
        try await glasses.receive(15, samples.status.encoded)
        await glasses.runtime.change(.brightness(1, automatic: false))
        let invalid = Message(
            type: 1,
            text: """
                {"generalStatus":{"battery":false,"brightness":true,"automaticBrightness":false}}
                """)
        try await glasses.receive(15, invalid.encoded)
        #expect(await glasses.runtime.state.info.battery == 91)
        #expect(await glasses.runtime.state.info.brightness == 5)
        #expect(await glasses.runtime.state.pendingChange == .brightness(1, automatic: false))
    }

    @Test func aNewlyInstalledAppInvalidatesTheWholeLauncherSelection() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        let original = ["calendar", "todo"]
        for inventory in [original, original + ["clock"]] {
            let report = try Message(type: 100, object: [
                "cmd": "sync_apps", "payload": ["data": ["apps": inventory.map { ["pkgName": $0] }]],
            ])
            try await glasses.receive(15, report.encoded)
        }
        #expect(await runtime.state.info.apps == original + ["clock"])
        _ = try await glasses.messages(on: 15)
        await runtime.showApps(["calendar"], replacing: original)
        #expect(await runtime.state.issue?.contains("app list changed") == true)
        #expect(await runtime.state.lastLauncherRequest == nil)
        #expect(try await glasses.messages(on: 15).isEmpty)
    }

    @Test func launcherVisibilityIsAnExplicitReplacementAndDoesNotChangeInstalledApps() async throws {
        try await glasses.connect()
        let runtime = glasses.runtime
        let report = Message(
            type: 100,
            text:
                #"{"cmd":"sync_apps","payload":{"data":{"version":2,"action":2,"apps":[{"pkgName":"calendar"},{"pkgName":"todo"}]}}}"#
        )
        try await glasses.receive(15, report.encoded)
        await runtime.showApps(["calendar"], replacing: ["calendar", "todo"])
        #expect(await runtime.state.info.apps == ["calendar", "todo"])
        #expect(await runtime.state.lastLauncherRequest == ["calendar"])
        await runtime.showApps(["invalid"], replacing: ["calendar", "todo"])
        #expect(await runtime.state.issue != nil)
        #expect(await runtime.state.lastLauncherRequest == ["calendar"])
        try await glasses.receive(15, report.encoded)
        #expect(await runtime.state.lastLauncherRequest == ["calendar"])
    }

    @Test func writesAreConfirmedByTheGlassesAndNeverReplayedAcrossConnections() async throws {
        let runtime = glasses.runtime
        try await glasses.connect()
        try await glasses.receive(15, samples.settings.encoded)
        #expect(await runtime.state.info.autoLock == 15)
        await runtime.change(.autoLock(25))
        #expect(await runtime.state.info.autoLock == 15)
        #expect(await runtime.state.pendingChange == .autoLock(25))
        try await glasses.receive(15, samples.settings.encoded)
        #expect(await runtime.state.pendingChange == .autoLock(25))
        let reply = Message(type: 4, text: #"{"generalSettings":{"autoLockTime":25}}"#)
        try await glasses.receive(15, reply.encoded)
        #expect(await runtime.state.info.autoLock == 25)
        #expect(await runtime.state.pendingChange == nil)
        await runtime.change(.autoLock(15))
        await runtime.handle(.closed(glasses.id, "Interrupted"))
        #expect(await runtime.state.pendingChange == nil)
        #expect(await runtime.state.info.autoLock == nil)
        #expect(await runtime.state.issue != nil)
        try await glasses.receive(15, samples.settings.encoded)
        #expect(await runtime.state.info.autoLock == nil)
    }

    @Test func invalidAndUnknownMessagesDoNotInvalidateTheConnection() async throws {
        try await glasses.connect()
        try await glasses.receive(15, samples.status.encoded)
        try await glasses.receive(15, Data([0xff]))
        try await glasses.receive(
            15, Message(type: 4, text: #"{"generalSettings":{"language":"xx","displayConfig":"{"}}"#).encoded)
        try await glasses.receive(255, Data([1]))
        let runtime = glasses.runtime
        #expect(await runtime.state.connection.ready)
        #expect(await runtime.state.info.battery == 91)
        #expect(await runtime.state.info.language == nil)
        let bundle = ["small.aisubtitle.segment": "1.4.0.1"]
        try await glasses.receive(6, CapabilityPacket.update(bundle).encoded())
        #expect(await runtime.state.info.capabilities == bundle)
        let apps = Message(
            type: 100,
            text: #"{"cmd":"sync_apps","payload":{"data":{"version":2,"action":2,"apps":[{"pkgName":"clock"}]}}}"#)
        try await glasses.receive(15, apps.encoded)
        #expect(await runtime.state.info.apps == ["clock"])
    }

    @Test func offlineAndUnsynchronizedWritesAreRejected() async throws {
        let runtime = glasses.runtime
        await runtime.change(.autoLock(15))
        #expect(await runtime.state.issue != nil)
        try await glasses.connect()
        await runtime.change(.autoLock(15))
        #expect(await runtime.state.issue != nil)
        #expect(await runtime.state.pendingChange == nil)
    }

    @Test func individualRefreshOnlyRequestsTheRelevantReport() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        _ = try await glasses.messages(on: 15)
        await glasses.runtime.refreshStorage()
        #expect(try await glasses.messages(on: 15).map(\.type) == [4])
        await glasses.runtime.refreshFocus()
        #expect(try await glasses.messages(on: 15).map(\.type) == [1])
    }
}

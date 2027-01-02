import Foundation
import Testing
@testable import ReiNeoKit

struct GlassesSettingsTests {
    @Test func repeatedDeviceReportsAndScreenPowerDoNotChangeVisibleInfo() throws {
        var info = GlassesInfo()
        try info.apply(status)
        let original = info
        try info.apply(status)
        try info.apply(Message.command(21, "screen_status", value: 1))
        #expect(info == original)
    }

    @Test func aWakeWordNeedsAKnownModeAndIsIndependentOfTheVoiceSwitch() throws {
        var info = GlassesInfo()
        let change = DeviceChange.wakeWord(.rayNeo)
        #expect(throws: DeviceChange.Issue.missing) { try change.message(for: info) }
        let current = Message(type: 4, text:
            #"{"generalSettings":{"voiceAssistantConfig":{"wakeupWord":2,"voiceWakeup":0}}}"#)
        try info.apply(current)
        #expect(change.confirmed(by: current, values: info))
        #expect(try change.message(for: info).object().nested("payload")?.integer("mode") == 2)
        for mode in ["0", "3", "true", "null"] {
            let report = try Message.command(17, "sync_ai_settings", data: "{\"ai_wakeup_word\":\(mode)}")
            try info.apply(report)
            #expect(info.wakeWord == nil)
            #expect(!change.confirmed(by: report, values: info))
            #expect(throws: DeviceChange.Issue.missing) { try change.message(for: info) }
        }
    }

    @Test func numericVoiceSettingsUseGlassesModesAndRejectUnmappedAccountLanguages() throws {
        var info = GlassesInfo()
        let codes = ["zh-CN", "yue-HK", "en-US", "fr-FR", "de-DE", "es-ES", "it-IT"]
        for (index, code) in codes.enumerated() {
            let mode = index + 1
            let report = try Message.command(17, "sync_ai_settings", data: "{\"ai_lang\":\(mode)}")
            try info.apply(report)
            #expect(info.voiceLanguage == code)
            let request = try DeviceChange.voiceLanguage(code).message(for: info)
            #expect(request.type == 16)
            #expect(try request.object()["cmd"] as? String == "set_ai_lang")
            let payload = try #require(try request.object().nested("payload"))
            #expect(payload.integer("mode") == mode)
            #expect(payload.integer("value") == 0)
            #expect(payload["data"] as? String == "")
        }
        #expect(throws: DeviceChange.Issue.unsupported) { try DeviceChange.voiceLanguage("ja-JP").message(for: info) }
        for value in ["0", "8", "-1", "true", "null"] {
            try info.apply(try .command(17, "sync_ai_settings", data: "{\"ai_lang\":\(value)}"))
            #expect(info.voiceLanguage == nil)
            #expect(throws: DeviceChange.Issue.missing) { try DeviceChange.voiceLanguage("en-US").message(for: info) }
        }
    }

    @Test func changingAReportedGlassesVoiceDoesNotChangeItsDisplayLanguage() throws {
        var info = GlassesInfo()
        try info.apply(settings)
        let voice = DeviceChange.voiceLanguage("ja-JP")
        #expect(throws: DeviceChange.Issue.self) { try voice.message(for: info) }
        try info.apply(Message(type: 4, text:
            #"{"generalSettings":{"language":"en-US","voiceAssistantConfig":{"language":"en-US"}}}"#))
        let change = try voice.message(for: info)
        #expect(change.type == 16)
        #expect(try change.object()["cmd"] as? String == "set_ai_lang")
        #expect(try change.object().nested("payload")?["data"] as? String == "ja-JP")
        #expect(!voice.confirmed(by: settings, values: info))
        let report = Message(type: 4, text:
            #"{"generalSettings":{"language":"en-US","voiceAssistantConfig":{"language":"ja-JP"}}}"#)
        try info.apply(report)
        #expect(voice.confirmed(by: report, values: info))
        #expect(info.language == "en-US")
    }

    @Test func indicatorBrightnessAlwaysRetainsTheMicAndDiagnosticsChoices() throws {
        var info = GlassesInfo()
        let input = Message(type: 4, text:
            #"{"generalSettings":{"privacyConfig":{"led_auto_light":1,"led_light":67,"log_switch":1,"mic_switch":0}}}"#)
        try info.apply(input)
        #expect(info.indicatorAutomatic == true && info.indicatorBrightness == 5)
        let change = DeviceChange.indicator(3, automatic: false)
        let data = try change.message(for: info).object().nested("payload")?.nested("data")
        #expect(data?["mic_switch"] as? Int == 0)
        #expect(data?["log_switch"] as? Int == 1)
        #expect(data?["led_light"] as? Int == 3)
        #expect(data?["led_auto_light"] as? Int == 0)
        #expect(throws: DeviceChange.Issue.self) { try DeviceChange.indicator(0, automatic: false).message(for: info) }
        let update = try Message.command(6, "privacy_config", data: Message.json(try #require(data)))
        try info.apply(update)
        #expect(info.indicatorBrightness == 3 && info.microphone == false)
        #expect(!change.confirmed(by: update, values: info))
    }

    @Test(arguments: [1, 17], [true, false])
    func outgoingBrightnessModesAreDifferentFromIncomingReports(level: Int, automatic: Bool) throws {
        let request = try DeviceChange.brightness(level, automatic: automatic).message(for: GlassesInfo())
        let payload = try #require(try request.object().nested("payload"))
        #expect(payload.integer("value") == level)
        #expect(payload.integer("mode") == (automatic ? 1 : 2))
    }

    @Test func displayAndWakeSettingsAcceptTheirEndpointsAndSingleSteps() throws {
        var info = GlassesInfo()
        try info.apply(settings)
        for height in 1...6 {
            let request = try DeviceChange.displayHeight(height).message(for: info)
            #expect(try request.object().nested("payload")?.nested("data")?.integer("height") == height)
        }
        for distance in 1...3 {
            let request = try DeviceChange.displayDistance(distance).message(for: info)
            #expect(try request.object().nested("payload")?.nested("data")?.integer("distance") == distance)
        }
        for angle in [0, 1, 69, 70] {
            let request = try DeviceChange.wakeAngle(angle).message(for: info)
            #expect(try request.object().nested("payload")?.nested("data")?.integer("headup_degree") == angle)
        }
        for seconds in [5, 10, 15, 25, 40, 60, 120] {
            let request = try DeviceChange.autoLock(seconds).message(for: info)
            #expect(try request.object().nested("payload")?.integer("value") == seconds)
        }
    }

    @Test(arguments: [
        DeviceChange.displayHeight(0), .displayHeight(7), .displayDistance(0), .displayDistance(4),
        .autoLock(-1), .autoLock(0), .autoLock(6), .autoLock(30), .autoLock(121),
        .wakeAngle(-1), .wakeAngle(71), .wakeAngle(90),
        .brightness(0, automatic: false), .brightness(18, automatic: false), .brightness(34, automatic: true),
    ])
    func unsupportedValuesCannotBeWritten(_ change: DeviceChange) throws {
        var info = GlassesInfo()
        try info.apply(settings)
        #expect(throws: DeviceChange.Issue.unsupported) { try change.message(for: info) }
    }

    @Test func reportedValuesOutsideTheInputRangesRemainReadableAndUnedited() throws {
        var info = GlassesInfo()
        try info.apply(Message(type: 4, text: """
            {"generalSettings":{"autoLockTime":30,"displayConfig":{"height":7,"distance":0},
             "wakeupConfig":{"headupDegree":85,"headupSwitch":1,"crownSwitch":0}}}
            """))
        #expect(info.autoLock == 30)
        #expect(info.height == 7 && info.distance == 0)
        #expect(info.wakeAngle == 85)
        for change in [DeviceChange.raiseToWake(false), .crownWake(2)] {
            let request = try change.message(for: info)
            #expect(try request.object().nested("payload")?.nested("data")?.integer("headup_degree") == 85)
        }
        for level in [0, 34] {
            try info.apply(Message(type: 1, object: ["generalStatus": ["brightness": level]]))
            #expect(info.brightness == level)
        }
    }

    let status = Message(type: 1, text: """
    {"generalStatus":{"battery":91,"brightness":5,"automaticBrightness":true,"isCharging":false,
      "focusMode":{"enable":0,"enableGlassClose":1,"policy":{"auto":0,"begin":"11:00","end":"13:00","weekday":[1,4]}}}}
    """)
    let settings = Message(type: 4, text: """
    {"generalSettings":{"autoLockTime":15,"language":"en-US","supportedLanguages":["en-US","ja-JP"],
    "displayConfig":{"distance":2,"height":1},"crownConfig":{"direction":1,"double":0,"longPress":7},
    "wakeupConfig":{"headupDegree":20,"headupSwitch":1,"crownSwitch":0},
    "privacyConfig":{"led_auto_light":1,"led_light":1,"log_switch":0,"mic_switch":1},
    "storageTotal":0,"storageUsed":0,"voiceAssistantConfig":{"enabled":1,"voiceWakeup":"0"}}}
    """)

    @Test func fullReportsAndChangesDoNotConflateMissingValuesWithZero() throws {
        var info = GlassesInfo()
        try info.apply(status)
        try info.apply(settings)
        #expect(info.battery == 91)
        #expect(info.charging == false)
        #expect(info.brightness == 5)
        #expect(info.automatic == true)
        #expect(info.storage == nil)
        #expect(info.wakeAngle == 20)
        #expect(info.voiceWake == false)
        #expect(info.language == "en-US")
        #expect(info.languages == ["en-US","ja-JP"])
        try info.apply(Message(type: 3, text: #"{"cmd":"battery_change","payload":{"value":0,"mode":2}}"#))
        #expect(info.battery == 0 && info.charging == true)
        #expect(info.brightness == 5 && info.automatic == true)
        try info.apply(Message(type: 3, text: #"{"cmd":"brightness_change","payload":{"value":0,"mode":1}}"#))
        #expect(info.brightness == 0 && info.automatic == false)
        #expect(throws: (any Error).self) { try info.apply(Message(type: 1, text: #"{"generalStatus":{"battery":999}}"#)) }
        #expect(info.battery == 0)
    }

    @Test func legacyCrownWakeIsPreservedButCannotBeAssignedAgain() throws {
        var info = GlassesInfo()
        let current = Message(
            type: 4, text: #"{"generalSettings":{"wakeupConfig":{"headupSwitch":1,"headupDegree":20,"crownSwitch":1}}}"#
        )
        try info.apply(current)
        #expect(info.crownWake == 1)
        #expect(DeviceChange.crownWakeActions(for: info) == [0, 2, 3, 4, 5])
        #expect(throws: DeviceChange.Issue.unsupported) { try DeviceChange.crownWake(1).message(for: info) }
        let angle = try DeviceChange.wakeAngle(25).message(for: info)
        #expect(try angle.object().nested("payload")?.nested("data")?.integer("crown_switch") == 1)
        let cards = try DeviceChange.crownWake(2).message(for: info)
        #expect(try cards.object().nested("payload")?.nested("data")?.integer("crown_switch") == 2)
        info.capabilities["small.recall.main"] = "1.0.0.0"
        #expect(DeviceChange.crownWakeActions(for: info) == [0, 2, 3, 4, 5, 6])
    }

    @Test(arguments: [3, 12, 13])
    func bothCrownGesturesSendTheSelectedAppValue(_ value: Int) throws {
        var info = GlassesInfo()
        try info.apply(settings)
        let tap = try DeviceChange.doubleTap(value).message(for: info)
        let hold = try DeviceChange.longPress(value).message(for: info)
        #expect(try tap.object().nested("payload")?.nested("data")?.integer("double") == value)
        #expect(try hold.object().nested("payload")?.nested("data")?.integer("longPress") == value)
    }

    @Test func writeRequestsKeepSiblingSettingsAndUseTheCorrectEnvelope() throws {
        var info = GlassesInfo()
        #expect(throws: (any Error).self) { try DeviceChange.doubleTap(3).message(for: info) }
        try info.apply(settings)
        try info.apply(status)
        let crown = try DeviceChange.doubleTap(3).message(for: info)
        #expect(crown.type == 5)
        let body = try crown.object()
        #expect(body["cmd"] as? String == "crown_config")
        let payload = try #require(body["payload"] as? [String:Any])
        #expect(payload["value"] as? Int == 1)
        let data = try #require(payload["data"] as? String)
        let inner = try JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String:Int]
        #expect(inner == ["double":3,"longPress":7])
        #expect(throws: (any Error).self) { try DeviceChange.language("other").message(for: info) }
        #expect(throws: (any Error).self) { try DeviceChange.longPress(1).message(for: info) }
        let voice = try DeviceChange.voiceWake(true).message(for: info)
        let params = try #require(voice.object()["payload"] as? [String:Any])
        #expect(voice.type == 16 && params["mode"] as? Int == 1 && params["value"] as? Int == 0)
        let focus = try DeviceChange.focus(true).message(for: info)
        let attributes = try #require(focus.object()["payload"] as? [String:Any])
        let details = try #require(attributes["data"] as? String)
        let policy = try JSONSerialization.jsonObject(with: Data(details.utf8)) as? [String:Any]
        #expect(policy?["begin"] as? String == "11:00")
        #expect(policy?["weekday"] as? [Int] == [1,4])
        #expect(info.doubleTap == 0 && info.focus == false)
    }

    @Test func onlyAFullReadbackConfirmsSettings() throws {
        var info = GlassesInfo()
        try info.apply(status)
        let change = DeviceChange.brightness(10, automatic:false)
        let partial = Message(type: 3, text: #"{"cmd":"brightness_change","payload":{"value":10,"mode":1}}"#)
        try info.apply(partial)
        #expect(!change.confirmed(by: partial, values: info))
        let full = Message(type: 1, text: #"{"generalStatus":{"brightness":10,"automaticBrightness":false}}"#)
        try info.apply(full)
        #expect(change.confirmed(by: full, values: info))
        #expect(!DeviceChange.brightness(9, automatic:false).confirmed(by: full, values: info))
        #expect(!DeviceChange.brightness(10, automatic:true).confirmed(by: full, values: info))
    }

    @Test func timeSyncReportsUnixSecondsAndUsesTheCurrentOffset() throws {
        let time = Date(timeIntervalSince1970: 1_800_000_012)
        let reply = try Message.clock(time, zone: #require(TimeZone(identifier:"Asia/Tokyo")))
        let body = try reply.object()
        #expect(body["cmd"] as? String == "sync_time")
        let json = try #require((body["payload"] as? [String: Any])?["data"] as? String)
        let clock = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String:Any]
        #expect(clock?["utc"] as? String == "1800000012")
        #expect(clock?["offset"] as? Int == 32400)
        #expect(clock?["timezone"] as? String == "Asia/Tokyo")
    }
}

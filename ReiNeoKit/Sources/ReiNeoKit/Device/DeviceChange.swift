import Foundation

public enum DeviceChange: Sendable, Equatable {
    case brightness(Int, automatic: Bool)
    case language(String), displayHeight(Int), displayDistance(Int), autoLock(Int)
    case doubleTap(Int), longPress(Int), naturalScroll(Bool)
    case raiseToWake(Bool), wakeAngle(Int), crownWake(Int), headGestures(Bool)
    case focus(Bool), microphone(Bool), voiceWake(Bool), assistant(Bool), voiceLanguage(String)
    case wakeWord(WakeWord)
    case focusSchedule(FocusSchedule, replacing: FocusSchedule)
    case indicator(Int, automatic: Bool)

    public static let brightnessRange = 1...17
    public static let displayHeightRange = 1...6
    public static let displayDistanceRange = 1...3
    public static let autoLockSeconds = [5, 10, 15, 25, 40, 60, 120]
    public static let wakeAngleRange = 0...70
    public static let doubleTapActions = [0,1,2,3,5,6,7,8,9,11,12,13,14]
    public static let longPressActions = [0,2,3,5,7,8,9,11,12,13,14]

    public static func crownWakeActions(for info: GlassesInfo) -> [Int] {
        [0, 2, 3, 4, 5] + (info.supportsRewind ? [6] : [])
    }

    enum Issue: LocalizedError {
        case missing, unsupported, changedSchedule
        var errorDescription: String? {
            switch self {
            case .missing: "Refresh the glasses to read their current settings first."
            case .unsupported: "These glasses don’t support that value."
            case .changedSchedule: "The Focus schedule changed on your glasses. Review the new times and try again."
            }
        }
    }

    var query: UInt32 {
        switch self {
        case .brightness, .focus, .focusSchedule: 1
        default: 4
        }
    }

    // The glasses replace the entire group, including controls the user didn't touch.
    var needsFreshValues: Bool {
        switch self {
        case .displayHeight, .displayDistance, .doubleTap, .longPress, .naturalScroll,
            .raiseToWake, .wakeAngle, .crownWake, .headGestures, .focus, .focusSchedule,
            .microphone, .indicator: true
        case .brightness, .language, .autoLock, .voiceWake, .wakeWord, .assistant, .voiceLanguage: false
        }
    }

    func message(for info: GlassesInfo) throws -> Message {
        switch self {
        case .brightness(let level, let automatic):
            guard Self.brightnessRange.contains(level) else { throw Issue.unsupported }
            // A write uses 1 for automatic and 2 for manual. Verify with generalStatus.
            return try .command(2, "brightness_change", value: level, mode: automatic ? 1 : 2)
        case .language(let code):
            guard info.languages.contains(code) else { throw Issue.unsupported }
            return try .command(5, "language_change", data: Message.json(["currentLang": code]))
        case .displayHeight, .displayDistance:
            guard var height = info.height, var distance = info.distance else { throw Issue.missing }
            if case .displayHeight(let value) = self {
                guard Self.displayHeightRange.contains(value) else { throw Issue.unsupported }
                height = value
            }
            if case .displayDistance(let value) = self {
                guard Self.displayDistanceRange.contains(value) else { throw Issue.unsupported }
                distance = value
            }
            return try .command(5, "display_config", data: Message.json(["height":height, "distance":distance]))
        case .autoLock(let seconds):
            guard Self.autoLockSeconds.contains(seconds) else { throw Issue.unsupported }
            return try .command(5, "auto_lock_time", value: seconds)
        case .doubleTap, .longPress, .naturalScroll:
            guard var tap = info.doubleTap, var press = info.longPress, var natural = info.naturalScroll else {
                throw Issue.missing
            }
            if case .doubleTap(let id) = self {
                guard Self.doubleTapActions.contains(id) else { throw Issue.unsupported }
                tap = id
            }
            if case .longPress(let id) = self {
                guard Self.longPressActions.contains(id) else { throw Issue.unsupported }
                press = id
            }
            if case .naturalScroll(let value) = self { natural = value }
            let data = try Message.json(["double":tap, "longPress":press])
            return try .command(5, "crown_config", value: natural ? 1 : 0, data: data)
        case .raiseToWake, .wakeAngle, .crownWake:
            guard var lift = info.raiseToWake, var angle = info.wakeAngle, var crown = info.crownWake else {
                throw Issue.missing
            }
            if case .raiseToWake(let value) = self { lift = value }
            if case .wakeAngle(let value) = self {
                guard Self.wakeAngleRange.contains(value) else { throw Issue.unsupported }
                angle = value
            }
            if case .crownWake(let value) = self {
                guard Self.crownWakeActions(for: info).contains(value) else { throw Issue.unsupported }
                crown = value
            }
            let data = try Message.json(["headup_switch":lift ? 1 : 0, "headup_degree":angle, "crown_switch":crown])
            return try .command(5, "wakeup_config", data: data)
        case .headGestures(let value):
            guard let mode = info.gestureMode else { throw Issue.missing }
            return try .command(5, "head_gestures", value: value ? 1 : 0, mode: mode)
        case .focus(let value):
            guard let data = info.focusPolicy, let allow = info.allowClose else { throw Issue.missing }
            var policy = try Message.jsonObject(data)
            policy["type"] = 1  // Manual toggle. A schedule update ignores the requested on/off state.
            return try .command(2, "focus_mode", value: value ? 1 : 0, mode: allow, data: Message.json(policy))
        case .focusSchedule(let next, let previous):
            guard let policy = info.focusPolicy, let allow = info.allowClose, let active = info.focus else {
                throw Issue.missing
            }
            guard previous == info.focusSchedule, next.weekdays == previous.weekdays else {
                throw Issue.changedSchedule
            }
            return try .command(2, "focus_mode", value: active ? 1 : 0, mode: allow, data: next.applying(to: policy))
        case .microphone, .indicator:
            guard var settings = info.privacy, settings["mic_switch"] != nil,
                  settings["log_switch"] != nil, settings["led_auto_light"] != nil,
                  settings["led_light"] != nil else { throw Issue.missing }
            if case .microphone(let enabled) = self {
                settings["mic_switch"] = enabled ? 1 : 0
            }
            if case .indicator(let value, let automatic) = self {
                guard (1...6).contains(value) else { throw Issue.unsupported }
                settings["led_auto_light"] = automatic ? 1 : 0
                settings["led_light"] = value
            }
            return try .command(5, "privacy_config", data: Message.json(settings))
        case .voiceWake(let enabled):
            guard info.voiceWake != nil else { throw Issue.missing }
            return try .command(16, "set_ai_voice_wakeup", mode: enabled ? 1 : 0)
        case .wakeWord(let word):
            guard info.wakeWord != nil else { throw Issue.missing }
            return try .command(16, "set_ai_wakeup_word", mode: word.rawValue)
        case .assistant(let enabled):
            guard info.assistantEnabled != nil else { throw Issue.missing }
            return try .command(16, "set_ai_state", mode: enabled ? 1 : 0)
        case .voiceLanguage(let code):
            guard info.voiceLanguage != nil else { throw Issue.missing }
            if let modes = info.voiceLanguageModes {
                guard let index = modes.firstIndex(of: code) else { throw Issue.unsupported }
                return try .command(16, "set_ai_lang", mode: index + 1)
            }
            guard !code.isEmpty, code.utf8.count <= 35,
                code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            else { throw Issue.unsupported }
            return try .command(16, "set_ai_lang", data: code)
        }
    }

    func confirmed(by message: Message, values info: GlassesInfo) -> Bool {
        switch self {
        case .voiceWake(let value): return (try? AssistantSettings.reported(by: message))?.voiceWake == value
        case .wakeWord(let word): return (try? AssistantSettings.reported(by: message))?.wakeWord == word
        case .assistant(let value): return (try? AssistantSettings.reported(by: message))?.enabled == value
        case .voiceLanguage(let code): return (try? AssistantSettings.reported(by: message))?.language == code
        case _ where message.type != query: return false
        case .brightness(let level, let auto): return info.automatic == auto && (auto || info.brightness == level)
        case .language(let code): return info.language == code
        case .displayHeight(let value): return info.height == value
        case .displayDistance(let value): return info.distance == value
        case .autoLock(let seconds): return info.autoLock == seconds
        case .doubleTap(let id): return info.doubleTap == id
        case .longPress(let id): return info.longPress == id
        case .naturalScroll(let value): return info.naturalScroll == value
        case .raiseToWake(let value): return info.raiseToWake == value
        case .wakeAngle(let angle): return info.wakeAngle == angle
        case .crownWake(let id): return info.crownWake == id
        case .headGestures(let value): return info.headGestures == value
        case .focus(let value): return info.focus == value
        case .focusSchedule(let schedule, _): return info.focusSchedule == schedule
        case .microphone(let value): return info.microphone == value
        case .indicator(let level, let auto):
            return info.indicatorAutomatic == auto && (auto || info.indicatorBrightness == level)
        }
    }
}

import Foundation

public enum WakeWord: Int, CaseIterable, Sendable {
    case xiaoLei = 1
    case rayNeo = 2
}

public struct GlassesInfo: Sendable, Equatable {
    func supports(_ name: String, minimum: [UInt32]) -> Bool {
        guard let value = capabilities[name] else { return false }
        let fields = value.split(separator: ".", omittingEmptySubsequences: false)
        let version = fields.compactMap { UInt32($0) }
        return fields.count == minimum.count && version.count == minimum.count
            && !version.lexicographicallyPrecedes(minimum)
    }

    public struct Storage: Sendable, Equatable {
        public let total: Int64
        public let used: Int64
    }

    public private(set) var battery: Int?
    public private(set) var charging: Bool?
    public private(set) var brightness: Int?
    public private(set) var automatic: Bool?
    public private(set) var focus: Bool?
    public private(set) var focusSchedule: FocusSchedule?
    public var canSetFocus: Bool { focus != nil && focusPolicy != nil && allowClose != nil }
    public private(set) var microphoneActive: Bool?
    public private(set) var firmware: String?
    public private(set) var model: String?
    public private(set) var chargingCase = ChargingCase()
    public private(set) var storage: Storage?
    public private(set) var language: String?
    public private(set) var languages: [String] = []
    public private(set) var height: Int?
    public private(set) var distance: Int?
    public private(set) var autoLock: Int?
    public private(set) var raiseToWake: Bool?
    public private(set) var wakeAngle: Int?
    public private(set) var crownWake: Int?
    public private(set) var naturalScroll: Bool?
    public private(set) var doubleTap: Int?
    public private(set) var longPress: Int?
    public private(set) var headGestures: Bool?
    public private(set) var microphone: Bool?
    public var indicatorAutomatic: Bool? {
        guard let flag = privacy?["led_auto_light"], flag == 0 || flag == 1 else { return nil }
        return flag == 1
    }
    public var indicatorBrightness: Int? {
        guard let level = privacy?["led_light"], (1...100).contains(level) else { return nil }
        return level <= 6 ? level : (level * 6 + 99) / 100
    }
    private var assistant: AssistantSettings?
    public var voiceWake: Bool? { assistant?.voiceWake }
    public var wakeWord: WakeWord? { assistant?.wakeWord }
    public var assistantEnabled: Bool? { assistant?.enabled }
    public var voiceLanguage: String? { assistant?.language }
    public var voiceLanguageModes: [String]? {
        assistant?.usesLanguageModes == true ? AssistantSettings.languages : nil
    }
    public internal(set) var lifeLog: Bool?
    public private(set) var apps: [String] = []
    public internal(set) var capabilities: [String: String] = [:]
    private(set) var focusPolicy: String?
    private(set) var allowClose: Int?
    private(set) var gestureMode: Int?
    private(set) var privacy: [String:Int]?
    private(set) var hasStatus = false
    private(set) var hasSettings = false
    var hasCapabilities = false
    private(set) var hasApps = false

    // A partial general report is useful to its recipients but cannot replace the first full read.
    var hasInitialStatus: Bool {
        hasStatus && battery != nil && charging != nil && brightness != nil && automatic != nil
            && microphoneActive != nil && canSetFocus && focusSchedule != nil
    }

    var hasInitialSettings: Bool {
        hasSettings && model != nil && firmware != nil && language != nil && !languages.isEmpty
            && microphone != nil && autoLock != nil && height != nil && distance != nil
            && raiseToWake != nil && wakeAngle != nil && crownWake != nil
            && naturalScroll != nil && doubleTap != nil && longPress != nil
            && headGestures != nil && gestureMode != nil && storage != nil
            && indicatorAutomatic != nil && indicatorBrightness != nil && privacy?["log_switch"] != nil
            && assistantEnabled != nil && voiceWake != nil && wakeWord != nil && voiceLanguage != nil
    }

    mutating func apply(_ message: Message) throws {
        let body = try message.object()
        switch message.type {
        case 1:
            guard let status = try body.nested("generalStatus") else { throw WireError.malformed }
            let percent = try status.reading("battery", in: 0...100)
            let level = try status.reading("brightness", in: 0...34)
            if let config = try status.nested("focusMode") {
                try updateFocus(config)
            } else {
                focus = nil
                focusSchedule = nil
                focusPolicy = nil
                allowClose = nil
            }
            battery = percent
            charging = status.flag("isCharging")
            brightness = level
            automatic = status.flag("automaticBrightness")
            microphoneActive = status.flag("micStatus")
            hasStatus = true
        case 4:
            guard let settings = try body.nested("generalSettings") else { throw WireError.malformed }
            try applySettings(settings)
            hasSettings = true
        case 77:
            try chargingCase.apply(body)
        case 17:
            if let update = try AssistantSettings.sync(body, previous: assistant) { assistant = update }
        case 3, 6, 21, 100:
            guard let payload = try body.nested("payload") else { return }
            let cmd = body["cmd"] as? String
            let value = payload.integer("value")
            let mode = payload.integer("mode")
            switch cmd {
            case "battery_change":
                guard let value, (0...100).contains(value) else { throw WireError.malformed }
                battery = value
                if let mode { charging = mode == 2 }
            case "brightness_change":
                guard let value, (0...34).contains(value) else { throw WireError.malformed }
                brightness = value
                if let mode { automatic = mode == 2 }
            case "mic_status": microphoneActive = payload.flag("value")
            case "privacy_config":
                guard let changes = try payload.nested("data") as? [String:Int] else { throw WireError.malformed }
                privacy = (privacy ?? [:]).merging(changes) { _, new in new }
                if let value = changes["mic_switch"] { microphone = value == 1 }
            case "focus_mode":
                focus = payload.flag("value")
                if let close = payload.flag("mode") { allowClose = close ? 1 : 0 }
                if let policy = try payload.nested("data") {
                    let existing = try focusPolicy.map(Message.jsonObject) ?? [:]
                    try updateFocusPolicy(existing.merging(policy) { _, new in new })
                }
            case "life_log_switch": lifeLog = payload.flag("value")
            case "auto_lock_time": autoLock = value
            case "head_gestures":
                headGestures = payload.flag("value")
                gestureMode = mode
            case "wakeup_config": if let data = try payload.nested("data") { updateWake(data) }
            case "display_config": if let data = try payload.nested("data") { updateDisplay(data) }
            case "language_change": language = try payload.nested("data")?["currentLang"] as? String
            case "crown_config":
                naturalScroll = payload.flag("value")
                if let data = try payload.nested("data") { updateCrown(data) }
            case "sync_apps" where message.type == 100:
                guard let content = try payload.nested("data"),
                      let entries = content["apps"] as? [[String:Any]] else { throw WireError.malformed }
                var packages: [String] = []
                for item in entries {
                    guard let package = item["pkgName"] as? String, !package.isEmpty else { throw WireError.malformed }
                    if !packages.contains(package) { packages.append(package) }
                }
                apps = packages
                hasApps = true
            default: break
            }
        default: break
        }
    }

    private mutating func updateFocus(_ config: [String:Any]) throws {
        focus = config.flag("enable")
        allowClose = config.flag("enableGlassClose").map { $0 ? 1 : 0 }
        if let policy = try config.nested("policy") {
            try updateFocusPolicy(policy)
        } else {
            focusSchedule = nil
            focusPolicy = nil
        }
    }

    private mutating func updateFocusPolicy(_ fields: [String: Any]) throws {
        var policy = fields
        if let automatic = fields.flag("auto") { policy["auto"] = automatic ? 1 : 0 }
        focusPolicy = try Message.json(policy)
        focusSchedule = FocusSchedule(policy)
    }

    private mutating func applySettings(_ settings: [String:Any]) throws {
        firmware = settings["firmwareVersion"] as? String
        if let version = settings["boxVersion"] as? String, !version.isEmpty { chargingCase.firmware = version }
        model = settings["productModel"] as? String
        language = settings["language"] as? String
        languages = settings["supportedLanguages"] as? [String] ?? []
        autoLock = settings.integer("autoLockTime")
        updateDisplay(try settings.nested("displayConfig") ?? [:])
        updateWake(try settings.nested("wakeupConfig") ?? [:])
        let crown = try settings.nested("crownConfig") ?? [:]
        naturalScroll = crown.flag("direction")
        updateCrown(crown)
        let gestures = try settings.nested("headGestures")
        headGestures = gestures?.flag("enabled")
        gestureMode = gestures?.integer("mode")
        let privacyConfig = try settings.nested("privacyConfig")
        privacy = privacyConfig as? [String:Int]
        microphone = privacyConfig?.flag("mic_switch")
        let config = try settings.nested("voiceAssistantConfig")
        // Some models report assistant settings separately, only once at connection.
        if config != nil || assistant?.independent != true {
            assistant = config.map { AssistantSettings(general: $0, previous: assistant) }
        }
        if let total = settings.integer("storageTotal"), let used = settings.integer("storageUsed"),
           total > 0, (0...total).contains(used) {
            storage = Storage(total: Int64(total), used: Int64(used))
        } else { storage = nil }
    }

    private mutating func updateWake(_ wake: [String:Any]) {
        func key(_ primary: String, _ alternate: String) -> String {
            wake[primary] == nil || wake[primary] is NSNull ? alternate : primary
        }
        raiseToWake = wake.flag(key("headupSwitch", "headup_switch"))
        wakeAngle = wake.integer(key("headupDegree", "headup_degree"))
        crownWake = wake.integer(key("crownSwitch", "crown_switch"))
    }

    private mutating func updateDisplay(_ display: [String:Any]) {
        height = display.integer("height")
        distance = display.integer("distance")
    }

    private mutating func updateCrown(_ config: [String:Any]) {
        doubleTap = config.integer("double")
        longPress = config.integer("longPress")
    }
}

struct AssistantSettings: Equatable, Sendable {
    // ai_lang and set_ai_lang use one-based modes, independent of the account's language list.
    static let languages = ["zh-CN", "yue-HK", "en-US", "fr-FR", "de-DE", "es-ES", "it-IT"]
    let enabled: Bool?
    let voiceWake: Bool?
    let wakeWord: WakeWord?
    let language: String?
    let usesLanguageModes: Bool
    let independent: Bool

    init(general: [String: Any], previous: Self? = nil) {
        enabled = general.flag("enabled")
        voiceWake = general.flag("voiceWakeup")
        let keepWord = previous?.independent == true && previous?.wakeWord != nil && general["wakeupWord"] == nil
        wakeWord = keepWord ? previous?.wakeWord : general.integer("wakeupWord").flatMap(WakeWord.init)
        usesLanguageModes = previous?.usesLanguageModes == true && general["language"] == nil
        independent = usesLanguageModes || keepWord
        language = usesLanguageModes
            ? previous?.language
            : (general["language"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private init(sync: [String: Any], previous: Self?) {
        enabled = sync["ai_state"] == nil ? previous?.enabled : sync.flag("ai_state")
        voiceWake = sync["ai_voice_wakeup"] == nil ? previous?.voiceWake : sync.flag("ai_voice_wakeup")
        wakeWord = sync["ai_wakeup_word"] == nil
            ? previous?.wakeWord : sync.integer("ai_wakeup_word").flatMap(WakeWord.init)
        if sync["ai_lang"] != nil {
            usesLanguageModes = true
            language = sync.integer("ai_lang").flatMap { mode in
                (1...Self.languages.count).contains(mode) ? Self.languages[mode - 1] : nil
            }
        } else {
            usesLanguageModes = previous?.usesLanguageModes ?? false
            language = previous?.language
        }
        independent = true
    }

    static func sync(_ body: [String: Any], previous: Self? = nil) throws -> Self? {
        guard body["cmd"] as? String == "sync_ai_settings" else { return nil }
        guard let data = try body.nested("payload")?.nested("data") else { throw WireError.malformed }
        return Self(sync: data, previous: previous)
    }

    static func reported(by message: Message) throws -> Self? {
        switch message.type {
        case 4:
            let config = try message.object().nested("generalSettings")?.nested("voiceAssistantConfig")
            return config.map { Self(general: $0) }
        case 17:
            return try sync(message.object())
        default:
            return nil
        }
    }
}

private extension Dictionary where Key == String, Value == Any {
    func reading(_ key: String, in range: ClosedRange<Int>) throws -> Int? {
        guard self[key] != nil, !(self[key] is NSNull) else { return nil }
        guard let value = integer(key), range.contains(value) else { throw WireError.malformed }
        return value
    }
}

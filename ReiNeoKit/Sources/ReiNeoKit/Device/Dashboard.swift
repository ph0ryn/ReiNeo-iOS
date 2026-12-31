import Foundation

public struct DashboardWidget: Sendable, Hashable, Identifiable {
    public let code: Int
    public let zone: String?
    private let occurrence: Int
    public var id: Self { self }

    public init(code: Int) {
        self.init(code, zone: nil, occurrence: 0)
    }

    public init(zone: String) {
        self.init(6, zone: zone, occurrence: 0)
    }

    fileprivate init(_ code: Int, zone: String?, occurrence: Int) {
        self.code = code
        self.zone = zone
        self.occurrence = occurrence
    }

    public static func city(_ identifier: String) -> String {
        let last = identifier.split(separator: "/").last.map(String.init) ?? identifier
        return last.replacingOccurrences(of: "_", with: " ")
    }
}

public struct DashboardLayout: Sendable, Equatable {
    public var enabled: Bool
    public var style: Int
    public var widgets: [DashboardWidget]
    public let canEditClocks: Bool
    private let original: String
    private let originalWidgets: [DashboardWidget]

    init(_ message: Message) throws {
        let root = try message.object()
        guard message.type == 19, root["cmd"] as? String == "dashboard_config",
            let payload = try root.nested("payload"), try payload.dashboardCode() == 0,
            var data = try payload.nested("data"),
            let mode = data.integer("simple_mode"), (0...2).contains(mode),
            let enabled = data.flag("widget_enable"),
            let style = data.integer("style"), (1...4).contains(style),
            let numbers = data["widgets"] as? [NSNumber],
            numbers.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() }),
            let ids = numbers as? [Int], ids.allSatisfy({ $0 > 0 }),
            var details = try data.nested("widgets_data")
        else { throw WireError.malformed }
        if let stocks = details["stock"] as? [[String: Any]] {
            // Config reports flatten this list. Updates require the stock object.
            details["stock"] = ["stock": stocks]
        }
        data["widgets_data"] = details
        original = try Message.json(data)
        self.enabled = enabled
        self.style = style
        let clock = try details.nested("clock")
        let zones = clock?["location_ids"] as? [String]
        let count = ids.filter { $0 == 6 }.count
        canEditClocks =
            count == (zones?.count ?? 0)
            && (details["clock"] == nil || zones != nil || clock?.isEmpty == true)
            && (zones ?? []).allSatisfy { TimeZone.knownTimeZoneIdentifiers.contains($0) }
            && Set(zones ?? []).count == count
        var clocks = (canEditClocks ? zones ?? [] : []).makeIterator()
        var seen: [Int: Int] = [:]
        let items = ids.map { id in
            let zone = id == 6 ? clocks.next() : nil
            let order = seen[id, default: 0]
            seen[id] = order + 1
            return DashboardWidget(id, zone: zone, occurrence: zone == nil ? order : 0)
        }
        widgets = items
        originalWidgets = items
    }

    func matches(_ other: Self) -> Bool {
        enabled == other.enabled && style == other.style && widgets == other.widgets
    }

    func encoded() throws -> String {
        guard (1...4).contains(style), Set(widgets).count == widgets.count,
            widgets.allSatisfy({ originalWidgets.contains($0) || (1...9).contains($0.code) }),
            var data = try JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any],
            var details = try data.nested("widgets_data")
        else { throw WireError.malformed }
        let clocks = widgets.filter { $0.code == 6 }
        if clocks != originalWidgets.filter({ $0.code == 6 }) {
            let zones = clocks.compactMap(\.zone)
            guard canEditClocks, zones.count == clocks.count,
                zones.allSatisfy({ TimeZone.knownTimeZoneIdentifiers.contains($0) })
            else { throw WireError.unsupported }
            var clock = try details.nested("clock") ?? [:]
            clock["location_ids"] = zones
            details["clock"] = clock
        }
        data["widgets"] = widgets.map(\.code)
        data["widget_enable"] = enabled ? 1 : 0
        data["style"] = style
        data["widgets_data"] = details
        return try Message.json(data)
    }
}

extension Dictionary where Key == String, Value == Any {
    func dashboardCode() throws -> Int {
        guard let result = integer("value") else { throw WireError.malformed }
        return result
    }
}

enum DashboardWire {
    private static func command(_ name: String, data: String, date: Date?) throws -> Message {
        let time = date.map { String(Int64($0.timeIntervalSince1970 * 1000)) } ?? "0"
        let message = try Message(
            type: 18,
            object: [
                "cmd": name, "payload": ["value": 0, "mode": 0, "data": data, "ts": time] as [String: Any],
            ])
        guard message.encoded.count <= 65531 else { throw WireError.tooLarge }
        return message
    }

    static func query() throws -> Message {
        try command("dashboard_config", data: "", date: nil)
    }

    static func update(_ layout: DashboardLayout, date: Date = .now) throws -> Message {
        try command("dashboard_update", data: layout.encoded(), date: date)
    }

    static func currentWeather(_ forecast: WeatherForecast, date: Date = .now) throws -> Message {
        let hour = forecast.current(at: date)
        let data = try Message.json([
            "location": forecast.language == "ja" ? "私の位置情報" : "My Location",
            "temp": hour.temperature, "icon": hour.icon, "des": hour.text,
            "temp_high": forecast.high, "temp_low": forecast.low,
        ])
        return try command("current_weather_update", data: data, date: date)
    }

    static func clocks(_ layout: DashboardLayout, date: Date = .now) throws -> Message {
        guard layout.canEditClocks else { throw WireError.unsupported }
        let clocks: [[String: Any]] = try layout.widgets.filter { $0.code == 6 }.map { slot in
            guard let id = slot.zone, let zone = TimeZone(identifier: id) else { throw WireError.unsupported }
            return [
                "location": DashboardWidget.city(id), "location_id": id, "timezone": id,
                "offset": zone.secondsFromGMT(for: date),
            ]
        }
        guard !clocks.isEmpty else { throw WireError.malformed }
        let bytes = try JSONSerialization.data(
            withJSONObject: clocks, options: [.sortedKeys, .withoutEscapingSlashes])
        return try command("clock_update", data: String(decoding: bytes, as: UTF8.self), date: date)
    }
}

import Foundation

/// These are local wall-clock minutes on the glasses. The weekday numbering is device-defined.
public struct FocusSchedule: Sendable, Equatable {
    public var automatic: Bool
    public var startMinute: Int
    public var endMinute: Int
    let weekdays: Set<Int>

    public var daysPerWeek: Int { weekdays.count }
    public var isValid: Bool {
        (0..<1440).contains(startMinute) && (0..<1440).contains(endMinute) && startMinute != endMinute
    }

    init?(_ fields: [String: Any]) {
        guard let automatic = fields.flag("auto"),
            let start = Self.minutes(fields["begin"] as? String),
            let end = Self.minutes(fields["end"] as? String),
            let days = fields["weekday"] as? [NSNumber], (1...7).contains(days.count),
            days.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && $0 as? Int != nil })
        else { return nil }
        let weekdays = Set(days.map(\.intValue))
        guard weekdays.count == days.count, weekdays.isSubset(of: 0...6) else { return nil }
        self.automatic = automatic
        self.startMinute = start
        self.endMinute = end
        self.weekdays = weekdays
    }

    private static func minutes(_ text: String?) -> Int? {
        guard let text, text.utf8.count == 5 else { return nil }
        let parts = text.split(separator: ":")
        guard parts.count == 2, parts.allSatisfy({ $0.utf8.count == 2 && $0.allSatisfy(\.isNumber) }),
            let hour = Int(parts[0]), hour < 24, let minute = Int(parts[1]), minute < 60
        else { return nil }
        return hour * 60 + minute
    }

    func applying(to policy: String) throws -> String {
        guard isValid else { throw DeviceChange.Issue.unsupported }
        func time(_ value: Int) -> String { String(format: "%02d:%02d", value / 60, value % 60) }
        var data = try Message.jsonObject(policy)
        data["type"] = 2
        data["auto"] = automatic ? 1 : 0
        data["begin"] = time(startMinute)
        data["end"] = time(endMinute)
        return try Message.json(data)
    }
}

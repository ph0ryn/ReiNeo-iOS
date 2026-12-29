import Foundation

/// Readings and alert pages belong to the current glasses connection.
public struct ChargingCase: Equatable, Sendable {
    public internal(set) var firmware: String?
    public private(set) var battery: Int?
    public private(set) var charging: Bool?
    public private(set) var containsGlasses: Bool?
    public private(set) var open: Bool?
    /// Signed tenths of a degree Celsius.
    public private(set) var temperature: Int?
    public private(set) var millivolts: Int?
    public private(set) var received: Date?
    public private(set) var history: History?

    public var reported: Bool { firmware != nil || received != nil || history != nil }

    mutating func apply(_ body: [String: Any]) throws {
        guard let payload = try body.nested("payload") else { throw WireError.malformed }
        switch body["cmd"] as? String {
        case "glasses_box_state", "", nil:
            let data = try payload.nested("data") ?? payload
            if let value = data["boxBatteryLevel"], !(value is NSNull) {
                guard let level = data.integer("boxBatteryLevel"), (0...100).contains(level) else {
                    throw WireError.malformed
                }
                battery = level
            }
            if let version = data["boxVersion"] as? String, !version.isEmpty { firmware = version }
            charging = data.flag("isCharging") ?? charging
            containsGlasses = data.flag("inBox") ?? containsGlasses
            open = data.flag("boxOpen") ?? open
            temperature = data.integer("currentTemp") ?? temperature
            millivolts = data.integer("currentVoltage") ?? millivolts
            received = .now
        case "glasses_box_abn":
            guard let page = try payload.nested("data") else { throw WireError.malformed }
            var updated = history ?? History()
            try updated.merge(page)
            history = updated
        default: break
        }
    }

    public struct History: Equatable, Sendable {
        public private(set) var cycles: Int?
        private var transfer: String?
        private var entries: [Int: Event] = [:]
        private var invalid: Set<Int> = []
        public var events: [Event] { entries.values.sorted { $0.id < $1.id } }
        public var excluded: Int { invalid.count }

        mutating func merge(_ page: [String: Any]) throws {
            guard let transferID = (page["transferId"] as? String) ?? page.integer("transferId").map(String.init),
                !transferID.isEmpty,
                let offset = page.integer("recordOffset"), offset >= 0,
                let count = page.integer("recordCount"), count >= 0,
                let rows = page["records"] as? [Any], rows.count <= count,
                offset <= Int.max - rows.count
            else { throw WireError.malformed }
            if transfer != transferID {
                self = History()
                transfer = transferID
            }
            if let count = page.integer("cycleCount"), count >= 0 { cycles = count }
            for (index, row) in rows.enumerated() {
                let id = offset + index
                if let event = Event(id: id, row: row) {
                    entries[id] = event
                    invalid.remove(id)
                } else {
                    entries[id] = nil
                    invalid.insert(id)
                }
            }
            // Do not allocate by offsets or a claimed record count.
            guard entries.count + invalid.count <= 4096 else { throw WireError.tooLarge }
        }
    }

    public struct Event: Identifiable, Equatable, Sendable {
        public enum Reading: Equatable, Sendable {
            case temperature(Int)
            case voltage(Int)
        }
        public enum State: Int, Sendable {
            case discharging, charging, resting, chargingAndDischarging
        }
        public let id: Int
        public let date: Date?
        public let measurement: Reading
        public let state: State?
        public let cell: Int?

        fileprivate init?(id: Int, row: Any) {
            guard let fields = row as? [Any], fields.count >= 4 else { return nil }
            func number(at index: Int) -> Int? {
                guard fields.indices.contains(index) else { return nil }
                if let text = fields[index] as? String { return Int(text) }
                guard let value = fields[index] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else {
                    return nil
                }
                return value as? Int
            }
            guard let kind = number(at: 0), number(at: 1) != nil, let reading = number(at: 2) else { return nil }
            switch kind {
            case 0: measurement = .temperature(reading)
            case 1: measurement = .voltage(reading)
            default: return nil
            }
            self.id = id
            if let seconds = number(at: 3), seconds > 0 {
                date = Date(timeIntervalSince1970: Double(seconds))
            } else {
                date = nil
            }
            state = number(at: 4).flatMap(State.init(rawValue:))
            cell = number(at: 5).flatMap { kind == 1 && $0 > 0 ? $0 : nil }
        }
    }
}

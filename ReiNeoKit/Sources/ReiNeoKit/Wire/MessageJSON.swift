import Foundation

extension Message {
    init(type: UInt32, object: [String: Any], data: Data = Data(), sequence: UInt32 = 0, mode: UInt32 = 0) throws {
        self.init(type: type, text: try Self.json(object), data: data, sequence: sequence, mode: mode)
    }

    static func json(_ object: [String:Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(object) else { throw WireError.malformed }
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: bytes, as: UTF8.self)
    }

    func object() throws -> [String:Any] {
        guard let result = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String:Any] else {
            throw WireError.malformed
        }
        return result
    }

    static func command(_ type: UInt32, _ command: String, value: Int = 0, mode: Int = 0,
                        data: String = "") throws -> Self {
        try Self(type: type, object: ["cmd": command, "payload": ["value": value, "mode": mode, "data": data]])
    }

    static func clock(_ date: Date = .now, zone: TimeZone = .current) throws -> Self {
        let info = try json(["utc": String(Int64(date.timeIntervalSince1970)),
                             "offset": zone.secondsFromGMT(for: date), "timezone": zone.identifier])
        return try command(5, "sync_time", data: info)
    }

    static func apps(visible: [String]? = nil) throws -> Self {
        var content: [String: Any] = ["version": 2, "action": visible == nil ? 1 : 2]
        if let visible { content["apps"] = visible.map { ["pkgName": $0] } }
        return try Self(type: 99, object: ["cmd": "sync_apps", "payload": ["data": content]])
    }
}

extension Dictionary where Key == String, Value == Any {
    func integer(_ key: String) -> Int? {
        guard let value = self[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        return value as? Int
    }

    func flag(_ key: String) -> Bool? {
        switch self[key] {
        case let number as NSNumber where number == 1: true
        case let number as NSNumber where number == 0: false
        case let string as String where string == "1": true
        case let string as String where string == "0": false
        default: nil
        }
    }

    func nested(_ key: String) throws -> [String:Any]? {
        if let string = self[key] as? String, !string.isEmpty {
            guard let result = try JSONSerialization.jsonObject(with: Data(string.utf8)) as? [String:Any]
            else { throw WireError.malformed }
            return result
        }
        return self[key] as? [String:Any]
    }
}

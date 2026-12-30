import Foundation

public struct LauncherShortcut: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
}

enum SLPLauncher {
    static let bootstrapLimit = 256
    private static let maximum: UInt32 = 4096
    private static let intervalMilliseconds: UInt32 = 2000
    private static let timeoutMilliseconds: UInt32 = 6000
    static let timeout = Duration.milliseconds(timeoutMilliseconds)

    struct Limits {
        let recordSize: Int
        let pingInterval: Duration
        let timeout: Duration
    }

    private static let launcher: UInt16 = 12
    private static let capabilities: [(id: UInt16, version: UInt16)] = [
        (1, 2), (2, 2), (3, 2), (4, 1), (5, 2), (8, 2), (9, 1), (launcher, 3), (16, 5), (17, 1),
    ]

    static let hello: Data = {
        // Version 3, phone, leader only, no preference, includes launcher kinds.
        var data = Data([3, 0, 1, 1, 0, 1])
        data.appendLE(UInt16(capabilities.count))
        data.appendLE(maximum)
        data.appendLE(intervalMilliseconds)
        data.appendLE(timeoutMilliseconds)
        for lane in SLPRecord.Lane.allCases {
            data.appendLE(UInt32(lane.rawValue))
            data.appendLE(UInt32(131_072) << lane.rawValue)
            data.appendLE(UInt64(1_048_576))
        }
        for capability in capabilities {
            data.appendLE(capability.id)
            data.appendLE(capability.version)
            data.appendLE(UInt32(capability.id == launcher ? 0 : 1))
        }
        data.append(contentsOf: [1, 1])  // One launcher kind, app.
        return data
    }()

    static func limits(_ bytes: Data) throws -> Limits {
        var input = bytes
        guard try input.take(5) == Data([3, 0, 2, 1, 2]) else { throw WireError.unsupported }
        let flags = try input.little(UInt8.self)
        let count = try input.little(UInt16.self)
        let limit = try input.little(UInt32.self)
        let interval = try input.little(UInt32.self)
        let timeout = try input.little(UInt32.self)
        guard flags == 1 || flags == 3, count == capabilities.count,
            (UInt32(bootstrapLimit)...maximum).contains(limit), interval > 0, timeout > interval
        else { throw WireError.unsupported }
        for lane in SLPRecord.Lane.allCases {
            guard try input.little(UInt32.self) == lane.rawValue,
                try input.little(UInt32.self) > 0, try input.little(UInt64.self) > 0
            else { throw WireError.malformed }
        }
        var remaining = Dictionary(uniqueKeysWithValues: capabilities.map { ($0.id, $0.version) })
        for _ in 0..<count {
            let id = try input.little(UInt16.self)
            let version = try input.little(UInt16.self)
            let required = try input.little(UInt32.self)
            guard remaining.removeValue(forKey: id) == version, required <= 1 else { throw WireError.unsupported }
        }
        guard try input.take(2) == Data([1, 1]) else { throw WireError.unsupported }
        if flags & 2 != 0 {
            // Validate the lengths in the optional render profile without opening a drawing session.
            let groups = try input.little(UInt16.self)
            _ = try input.take(Int(groups) * 4 + 20)
            let formats = try input.little(UInt16.self)
            _ = try input.take(Int(formats) * 4)
            let options = try input.little(UInt16.self)
            _ = try input.take(Int(options))
        }
        guard input.isEmpty else { throw WireError.malformed }
        // Never generate traffic faster or wait longer than the offer made by this phone.
        return Limits(
            recordSize: Int(limit),
            pingInterval: .milliseconds(max(interval, intervalMilliseconds)),
            timeout: .milliseconds(min(timeout, timeoutMilliseconds)))
    }

    static func shortcuts(_ bytes: Data) throws -> [LauncherShortcut] {
        var input = bytes
        func readString() throws -> String {
            let size = try input.little(UInt32.self)
            guard let text = String(data: try input.take(Int(size)), encoding: .utf8) else {
                throw WireError.malformed
            }
            return text
        }

        let count = try input.little(UInt32.self)
        guard count <= 128 else { throw WireError.tooLarge }
        var seen = Set<String>()
        var entries: [LauncherShortcut] = []
        for _ in 0..<count {
            let id = try readString()
            guard !id.isEmpty, seen.insert(id).inserted else { throw WireError.malformed }
            // Names are sent in en-US, zh-CN, zh-TW order.
            let names = try [readString(), readString(), readString()]
            entries.append(LauncherShortcut(id: id, name: names.first { !$0.isEmpty } ?? id))
        }
        guard input.isEmpty else { throw WireError.malformed }
        return entries
    }
}

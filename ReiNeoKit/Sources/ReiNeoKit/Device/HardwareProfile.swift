import Foundation

/// Hardware properties are distinct from the glasses' installed apps and their capabilities.
public struct HardwareProfile: Sendable, Equatable {
    public enum Feature: String, CaseIterable, Sendable {
        case display
        case camera
        case audioTX = "audio_tx"
        case audioRX = "audio_rx"
        case imu
        case vad
        case microphoneSwitching = "mic_switching"
    }

    public let firmware: String
    public let model: String
    public let width: Int?
    public let height: Int?
    public let density: Int?
    public let colorMode: Int?
    public let imageBuffer: Int?
    public let features: [Feature: Bool]

    static let request = Message(type: 97, text: "{}")

    static func canQuery(_ os: String) -> Bool {
        var value = os.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("Strix OS") {
            value.removeFirst("Strix OS".count)
            value = value.trimmingCharacters(in: .whitespaces)
        }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
            parts.allSatisfy({ part in
                (1...9).contains(part.utf8.count) && part.utf8.allSatisfy { (48...57).contains($0) }
            })
        else { return false }
        return !parts.compactMap { UInt32($0) }.lexicographicallyPrecedes([1, 0, 8, 0])
    }

    init(_ message: Message) throws {
        guard message.type == 98, message.version == 1, message.data.isEmpty else { throw WireError.malformed }
        let body = try message.object()
        guard let version = (body["fw_version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            let name = (body["hw_model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !version.isEmpty, !name.isEmpty
        else { throw WireError.malformed }
        firmware = version
        model = name
        let display = try body.profileObject("display_info")
        let resolution = try display.profileObject("resolution")
        width = try resolution.profileNumber("width_px", minimum: 1)
        height = try resolution.profileNumber("height_px", minimum: 1)
        density = try display.profileNumber("density_dpi", minimum: 1)
        colorMode = try display.profileNumber("color_mode")
        let flags = try body.profileObject("features")
        imageBuffer = try flags.profileNumber("image_chunk_buffer", minimum: 0)
        _ = try flags.profileObject("shadow")
        var reported: [Feature: Bool] = [:]
        for feature in Feature.allCases {
            guard let value = flags[feature.rawValue] else { continue }
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                throw WireError.malformed
            }
            reported[feature] = flag.boolValue
        }
        features = reported
    }
}

extension Dictionary where Key == String, Value == Any {
    fileprivate func profileObject(_ key: String) throws -> [String: Any] {
        guard let value = self[key] else { return [:] }
        guard let object = value as? [String: Any] else { throw WireError.malformed }
        return object
    }

    fileprivate func profileNumber(_ key: String, minimum: Int = .min) throws -> Int? {
        guard self[key] != nil else { return nil }
        guard let value = integer(key), value >= minimum else { throw WireError.malformed }
        return value
    }
}

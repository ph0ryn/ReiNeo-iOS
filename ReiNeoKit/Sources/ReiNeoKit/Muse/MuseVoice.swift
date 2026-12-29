import Foundation

extension Muse {
    init(assistantVoice data: Data) throws {
        if data.count == 249 || data.count == 9 {
            var wrapped = Data([14])
            wrapped.appendLE(UInt16(data.count))
            try self.init(wrapped + data)
        } else {
            guard data.first == 14 else { throw WireError.malformed }
            try self.init(data)
        }
    }
}

enum MuseVoiceStatus: UInt8, Error {
    case ok = 0
    case timeout = 1
    case network = 4
    case service = 5
    case invalid = 8
    case tooLong = 10
    case empty = 11

    init(_ error: Error) {
        switch error {
        case VoiceFailure.timedOut: self = .timeout
        case VoiceFailure.disconnected, CloudError.serviceUnavailable, is URLError: self = .network
        case VoiceFailure.rejected, CloudError.signInRequired, CloudError.notProvisioned: self = .service
        case let status as MuseVoiceStatus: self = status
        default: self = .invalid
        }
    }

    func packets(_ turn: UInt32, text: String) -> [Muse] {
        guard self == .ok, text.contains(where: { $0.isLetter || $0.isNumber }) else {
            return [.voiceText(turn, (self == .ok ? Self.empty : self).rawValue, part: 0, count: 1, text: "")]
        }
        var parts: [String] = []
        var part = ""
        for scalar in text.unicodeScalars {
            if part.utf8.count + scalar.utf8.count > 1023 {
                parts.append(part)
                part = ""
                if parts.count == Int(UInt16.max) { return Self.tooLong.packets(turn, text: "") }
            }
            part.unicodeScalars.append(scalar)
        }
        parts.append(part)
        return parts.enumerated().map {
            .voiceText(turn, rawValue, part: UInt16($0.offset), count: UInt16(parts.count), text: $0.element)
        }
    }
}

struct MuseAudioWindow {
    let legacy: Bool
    private var next: UInt32 = 0
    private var buffered: [UInt32: Data] = [:]

    init(legacy: Bool) { self.legacy = legacy }

    mutating func add(_ index: UInt32, _ audio: Data) throws -> [Data] {
        guard index < (legacy ? 600 : 3000) else { throw MuseVoiceStatus.tooLong }
        guard index >= next, legacy || index - next < 128, buffered[index] == nil else {
            throw MuseVoiceStatus.invalid
        }
        buffered[index] = audio
        if legacy { return [] }
        var released: [Data] = []
        while let bytes = buffered.removeValue(forKey: next) {
            released.append(bytes)
            next += 1
        }
        return released
    }

    func finish(total: UInt32) throws -> [Data] {
        guard total > 0, total == next + UInt32(buffered.count) else { throw MuseVoiceStatus.invalid }
        guard legacy else {
            guard buffered.isEmpty else { throw MuseVoiceStatus.invalid }
            return []
        }
        return try (0..<total).map {
            guard let bytes = buffered[$0] else { throw MuseVoiceStatus.invalid }
            return bytes
        }
    }
}

struct MuseTranscript {
    private var confirmed = ""
    private var interim = ""
    var text: String { confirmed + interim }
    var hasInterim: Bool { !interim.isEmpty }

    mutating func accept(_ value: String, final: Bool) throws {
        guard value.utf8.count + confirmed.utf8.count <= 65535 else { throw MuseVoiceStatus.tooLong }
        // A final can repeat the entire sentence even when earlier callbacks were incremental.
        if !confirmed.isEmpty, value.hasPrefix(confirmed),
            !final || (!interim.isEmpty && (value.hasPrefix(text) || text.hasPrefix(value)))
        {
            interim = String(value.dropFirst(confirmed.count))
        } else {
            interim = value
        }
        if final {
            confirmed += interim
            interim = ""
        }
    }

    func settleDelay(legacy: Bool, updated: Bool) -> Duration? {
        if hasInterim { return legacy ? .milliseconds(1500) : nil }
        guard !confirmed.isEmpty else { return nil }
        return .milliseconds(legacy || updated ? 400 : 1500)
    }
}

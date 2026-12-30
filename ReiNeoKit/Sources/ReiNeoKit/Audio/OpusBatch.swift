import AudioToolbox
import Foundation

/// One or more complete packets from a glasses audio message.
struct OpusBatch: Sendable {
    static let size = 240
    static let rate = 16_000
    let bytes: Data
    let samples: Int
    var packets: Int { bytes.count / Self.size }

    static func format(header: UInt8) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0,
            mChannelsPerFrame: header & 4 == 0 ? 1 : 2, mBitsPerChannel: 0, mReserved: 0)
    }

    init(_ data: Data) throws {
        guard !data.isEmpty, data.count.isMultiple(of: Self.size) else { throw WireError.truncated }
        var total = 0
        for offset in stride(from: data.startIndex, to: data.endIndex, by: Self.size) {
            total += try Self.samples(in: data, at: offset)
        }
        bytes = data
        samples = total
    }

    /// RFC 6716 §3.1. Durations are in samples at the glasses' 16 kHz output rate.
    static func samples(in data: Data, at offset: Int) throws -> Int {
        let header = Int(data[offset])
        let config = header >> 3
        let duration: Int =
            switch config {
            case 0..<12: [160, 320, 640, 960][config % 4]
            case 12..<16: [160, 320][config % 2]
            default: 40 << (config % 4)
            }
        let count: Int =
            switch header & 3 {
            case 0: 1
            case 3: Int(data[offset + 1] & 0x3f)
            default: 2
            }
        guard count > 0, duration * count <= 1_920 else { throw WireError.malformed }
        return duration * count
    }

    var individualPackets: [Data] {
        stride(from: bytes.startIndex, to: bytes.endIndex, by: Self.size).map {
            Data(bytes[$0..<($0 + Self.size)])
        }
    }
}

/// Finalize a raw spool in a separate file. A process exit before AudioFileClose
/// would otherwise lose the packet table and make the entire recording unreadable.
enum OpusArchive {
    static func save(from source: URL, to output: URL) throws -> Int {
        let input = try FileHandle(forReadingFrom: source)
        let length = try input.seekToEnd()
        try input.seek(toOffset: 0)
        let count = Int(length) / OpusBatch.size
        guard count > 0 else {
            try input.close()
            return 0
        }
        let first = try input.read(upToCount: 1)
        guard let header = first?.first else { throw WireError.truncated }
        try input.seek(toOffset: 0)
        var format = OpusBatch.format(header: header)
        var file: AudioFileID?
        try check(AudioFileCreateWithURL(output as CFURL, kAudioFileCAFType, &format, .eraseFile, &file))
        guard let file else { throw RecordingError.unavailable }
        var samples = 0
        do {
            var offset = 0
            while offset < count {
                let packets = min(256, count - offset)
                let size = packets * OpusBatch.size
                guard let data = try input.read(upToCount: size), data.count == size else {
                    throw WireError.truncated
                }
                let descriptions = try (0..<packets).map { index in
                    let start = index * OpusBatch.size
                    let frames = try OpusBatch.samples(in: data, at: data.startIndex + start)
                    samples += frames
                    return AudioStreamPacketDescription(
                        mStartOffset: Int64(start), mVariableFramesInPacket: UInt32(frames),
                        mDataByteSize: UInt32(OpusBatch.size))
                }
                var written = UInt32(packets)
                try data.withUnsafeBytes { bytes in
                    guard let address = bytes.baseAddress else { throw WireError.truncated }
                    try check(
                        AudioFileWritePackets(
                            file, false, UInt32(size), descriptions, Int64(offset), &written, address))
                }
                guard written == packets else { throw RecordingError.unavailable }
                offset += packets
            }
            try input.close()
        } catch {
            AudioFileClose(file)
            throw error
        }
        try check(AudioFileClose(file))
        return samples
    }

    private static func check(_ code: OSStatus) throws {
        guard code == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(code)) }
    }
}

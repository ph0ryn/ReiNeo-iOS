import AVFAudio
import Foundation

/// Decodes accepted Opus packets only for the visible level display.
struct OpusMeter {
    private var decoder: Decoder?

    mutating func levels(in batch: OpusBatch) throws -> [Float] {
        let bytes = batch.bytes
        var levels: [Float] = []
        for start in stride(from: bytes.startIndex, to: bytes.endIndex, by: OpusBatch.size) {
            let format = OpusBatch.format(header: bytes[start])
            if decoder?.channels != format.mChannelsPerFrame {
                decoder = try Decoder(format)
            }
            guard let decoder else { throw WireError.unsupported }
            levels.append(try decoder.level(bytes[start..<(start + OpusBatch.size)]))
        }
        return levels
    }

    private final class Decoder {
        let channels: UInt32
        let converter: AVAudioConverter
        let input: AVAudioCompressedBuffer
        let output: AVAudioPCMBuffer

        init(_ format: AudioStreamBasicDescription) throws {
            var format = format
            channels = format.mChannelsPerFrame
            guard let source = AVAudioFormat(streamDescription: &format),
                let target = AVAudioFormat(standardFormatWithSampleRate: format.mSampleRate, channels: channels),
                let converter = AVAudioConverter(from: source, to: target),
                let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 1920)
            else { throw WireError.unsupported }
            self.converter = converter
            self.output = output
            input = AVAudioCompressedBuffer(format: source, packetCapacity: 1, maximumPacketSize: OpusBatch.size)
        }

        func level(_ bytes: Data) throws -> Float {
            let frames = try OpusBatch.samples(in: bytes, at: bytes.startIndex)
            guard let descriptions = input.packetDescriptions else { throw WireError.unsupported }
            bytes.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: bytes.count)
            input.byteLength = UInt32(bytes.count)
            input.packetCount = 1
            descriptions[0] = AudioStreamPacketDescription(
                mStartOffset: 0, mVariableFramesInPacket: UInt32(frames), mDataByteSize: UInt32(bytes.count))
            output.frameLength = 0
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { [input] _, status in
                guard !supplied else {
                    status.pointee = .noDataNow
                    return nil
                }
                supplied = true
                status.pointee = .haveData
                return input
            }
            if let error { throw error }
            guard status != .error, output.frameLength > 0, let pcm = output.floatChannelData else {
                throw WireError.malformed
            }
            let count = Int(output.frameLength)
            var energy: Float = 0
            for channel in 0..<Int(channels) {
                for i in 0..<count {
                    let value = pcm[channel][i]
                    energy += value * value
                }
            }
            let mean = energy / Float(count * Int(channels))
            guard mean.isFinite else { throw WireError.malformed }
            // Map -60...0 dBFS to the visible range, keeping silence at zero.
            return min(1, max(0, 1 + log10(max(mean, 1e-6)) / 6))
        }
    }
}

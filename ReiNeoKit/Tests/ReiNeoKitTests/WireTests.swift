import Foundation
import Testing
@testable import ReiNeoKit

struct WireTests {
    @Test func preservesAddressSliceAndReservedHeaderBitsWhenReencoding() throws {
        let packet = Frame(number: 0x4567, bus: 14, payload: Data([8, 1]), needsAck: true,
                           address: 0x21, slice: Data([0, 1, 2]), reservedFlags: 0x14)
        let bytes = try packet.encode()
        #expect(bytes.prefix(12) == Data([0xaa, 0x55, 0, 10, 0x45, 0x67, 0x77, 0x21, 0, 1, 2, 14]))
        var parser = FrameDecoder()
        #expect(parser.append(bytes) == [.success(packet)])
        #expect(throws: WireError.tooLarge) {
            try Frame(number: 0, bus: 14, payload: Data(), slice: Data(count: 8)).encode()
        }
        #expect(throws: WireError.tooLarge) {
            try Frame(number: 0, bus: 14, payload: Data(count: 65531), address: 0).encode()
        }
    }

    @Test func aStaleLengthPrefixDoesNotSwallowFramesAfterWake() throws {
        var parser = FrameDecoder()
        let now = ContinuousClock.now
        let stale = Data([0xaa, 0x55, 0xff, 0xff, 1, 1, 0, 13])
        #expect(parser.append(stale, now: now).isEmpty)
        let frame = Frame(number: 7, bus: 6, payload: Data([123, 125]))
        let result = parser.pieces(try frame.encode(), now: now.advanced(by: .seconds(31)))
        #expect(result.map(\.result) == [.failure(.truncated), .success(frame)])
        #expect(result.map(\.length) == [stale.count, 12])
    }

    @Test func frameBoundariesAndAcknowledgment() throws {
        #expect(Frame.checksum(Data("123456789".utf8)) == 0x31c3)
        let original = Frame(number: 65535, bus: 15, payload: Data(0...255), needsAck: true)
        let packet = try original.encode()
        #expect(packet.prefix(8) == Data([0xaa, 0x55, 1, 4, 0xff, 0xff, 1, 15]))
        let reply = try #require(original.acknowledgment)
        #expect(reply.number == original.number)
        #expect(reply.bus == original.bus)
        #expect(reply.acknowledgment == nil)
        let ack = try reply.encode()
        #expect(ack.prefix(2) == Data([0x55, 0xaa]))
        for split in 0..<packet.count {
            var decoder = FrameDecoder()
            #expect(decoder.append(packet.prefix(split)).isEmpty)
            let frames = decoder.append(packet.dropFirst(split) + ack)
            #expect(frames == [.success(original), .success(reply)])
        }
    }

    @Test func corruptDataIsNeverDispatchedAndNextFrameSurvives() throws {
        let valid = Frame(number: 9, bus: 19, payload: Data([0, 1, 2]))
        let bytes = try valid.encode()
        var broken = bytes
        broken[8] ^= 1
        var decoder = FrameDecoder()
        let received = decoder.append(broken + bytes)
        #expect(received == [.failure(.checksum), .success(valid)])
        #expect(decoder.append(Data([0xaa, 0x55, 0, 3, 4, 2, 9, 8, 7]) + bytes).last == .success(valid))
        #expect(throws: WireError.tooLarge) {
            try Frame(number: 0, bus: 15, payload: Data(count: 65532)).encode()
        }
    }

    @Test func protobufMatchesUnsignedSequenceAndSkipsUnknownFields() throws {
        let vector = Data([8, 1, 16, 1, 40, 255, 255, 255, 255, 15, 48, 1])
        let message = Message(type: 1, sequence: UInt32.max, mode: 1)
        #expect(message.encoded == vector)
        #expect(try Message(decoding: vector + [0x3a, 2, 0, 1]) == message)
        let audio = Message(type: 14, text: #"{"sid":"テスト"}"#, data: Data(0...255))
        #expect(try Message(decoding: audio.encoded) == audio)
        for invalid: Data in [Data([16, 128]), Data([26, 5, 4]), Data([16, 255, 255, 255, 255, 16]), Data([0])] {
            #expect(throws: WireError.self) { try Message(decoding: invalid) }
        }
    }

    @Test func nestedTLVRejectsTruncation() throws {
        let data = Data([17, 0, 4, 16, 0, 1, 2])
        let field = try #require(TLV.parse(data).first)
        #expect(try TLV.parse(field.value) == [TLV(16, [2])])
        #expect(field.encoded == data)
        #expect(throws: WireError.self) { try TLV.parse(data.dropLast()) }
    }
}

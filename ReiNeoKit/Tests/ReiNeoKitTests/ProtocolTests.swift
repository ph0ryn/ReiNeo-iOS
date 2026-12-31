import Foundation
import Testing
@testable import ReiNeoKit

struct ProtocolTests {
    @Test func businessPayloadFormatsStayDistinct() throws {
        let plain = Data(#"{"type":1}"#.utf8)
        #expect(CapabilityPacket.queryBytes == plain)
        #expect(try CapabilityPacket.query.encoded() == plain)
        #expect(try Payload(bus: 6, bytes: plain) == .capabilities(.query))
        #expect(try Payload(bus: 16, bytes: Data([31,0,1,2])) == .pairing([TLV(31,[2])]))
        #expect(try Payload(bus: 28, bytes: Data([3,1,0,1])) == .muse(.readyAck))
        let bytes = Message(type: 3, data: Data([8,9])).encoded
        for bus: UInt8 in [9,11,13,14,15,19,20,21,22,23,25,27,29,32] {
            guard case .message(let receivedBus, let message) = try Payload(bus: bus, bytes: bytes) else {
                Issue.record("Expected a message on bus \(bus)")
                continue
            }
            #expect(receivedBus == bus)
            #expect(message == Message(type: 3, data: Data([8,9])))
            #expect(message.encoded == bytes)
        }
        for bus: UInt8 in [0,1,2,3,4,5,7,8,10,12,24,30,31,33,99] {
            #expect(try Payload(bus: bus, bytes: bytes) == .opaque(bus, bytes))
        }
        #expect(throws: WireError.self) { try Message(decoding: Data([0x12,1,1])) }
    }

    @Test func capabilityReplyNeedsAnExplicitResultAndWellFormedVersions() throws {
        let item = Data(#"{"type":2,"ret":"OK","capabilities":[{"small.aisubtitle.segment":"1.4.0.1"}]}"#.utf8)
        let packet = try CapabilityPacket(item)
        #expect(packet == .response("OK", ["small.aisubtitle.segment":"1.4.0.1"]))
        #expect(try CapabilityPacket(packet.encoded()) == packet)
        for text in [#"{"type":2}"#, #"{"type":3,"capabilities":[{"bad":"123"}]}"#,
                     #"{"type":3,"capabilities":[{"app.a.b":"1.0.0.0"},{"app.a.b":"2.0.0.0"}]}"#] {
            #expect(throws: (any Error).self) { try CapabilityPacket(Data(text.utf8)) }
        }
    }

    @Test func museUsesLittleEndianLengthsAndPreservesLiveStatus() throws {
        let bytes = Data([6,11,0, 4,3,2,1, 1,0,0,0, 9,8,7])
        let operation = Muse.data(0x01020304, 1, Data([9,8,7]))
        #expect(try operation.encoded() == bytes)
        #expect(try Muse(bytes) == operation)
        #expect(try Muse(Data([11,1,0,3])) == .status(enabled: nil, state: 3))
        #expect(try Muse(Data([11,2,0,1,3])) == .status(enabled: true, state: 3))
        for invalid: Data in [Data([10,0,0]), bytes.dropLast(), Data([3,0,1,1]), Data([14,2,0,0,0])] {
            #expect(throws: WireError.self) { try Muse(invalid) }
        }
        #expect(throws: WireError.self) { try Muse.data(1, 1, Data(count:1025)).encoded() }
        #expect(throws: WireError.self) { try Muse.data(1, 0, Data([0])).encoded() }
        let connect = Muse.open(7, 0, host: "example.com", port: 443)
        #expect(try Muse(connect.encoded()) == connect)
    }

    @Test func slpFragmentsRoundTripOutOfOrderAndRejectConflicts() throws {
        let record = SLPRecord(kind: .request, lane: .bulk, opcode: 0x0611, request: 42,
                               session: 20, scope: 2, body: Data(0...255))
        let whole = try record.encoded()
        #expect(whole.count == 288)
        #expect(whole.prefix(12) == Data([83,76,80,50,32,0,1,2,17,6,0,0]))
        #expect(try SLPRecord(decoding: whole) == record)
        let parts = try record.split(maximum: 110, identity: 10)
        #expect(parts.count == 4)
        var assembly = SLPAssembly()
        for part in parts.dropFirst().reversed() {
            #expect(try assembly.receive(SLPRecord(decoding: part.encoded())) == nil)
        }
        #expect(try assembly.receive(parts[0]) == record)
        #expect(throws: WireError.self) { try SLPRecord(decoding: whole.dropLast()) }
        var conflict = parts[0]
        conflict.body[0] ^= 1
        _ = try assembly.receive(parts[0])
        #expect(throws: WireError.self) { try assembly.receive(conflict) }
    }
}

@Test func museRoundTripsControlAudioTextAndTransferEvents() throws {
    let cases: [Muse] = [
        .enabled(true), .ready(false), .readyAck, .open(7, 0, host: "example.com", port: 443),
        .close(7, 0), .opened(7, true), .data(1, 3, Data(count: 1024)), .ack(Data([1, 2])),
        .error(12, 2), .error(13, nil), .reset(Data()), .status(enabled: nil, state: 3),
        .getStatus, .config(Data([0])), .voice(9, 0, flag: 1, audio: Data(count: 240)),
        .voice(9, 1, flag: 0, audio: Data(count: 240)), .voice(9, 2, flag: 2, audio: Data()),
        .voiceText(9, 0, part: 0, count: 1, text: "日本語"),
        .token("mgst_test-value"), .tokenResult(0), .pairingResult(1), .getTokenStatus,
        .tokenStatus(0, 0), .pairing(true), .offline, .pairingStatus(1), .getPairingMode,
    ]
    for item in cases {
        let bytes = try item.encoded()
        #expect(try Muse(bytes) == item)
        #expect(throws: WireError.self) { try Muse(bytes.dropLast()) }
    }
    #expect(throws: WireError.self) { try Muse.token("bad").encoded() }
}

extension SLPRecord {
    func split(maximum: Int, identity: UInt32) throws -> [SLPRecord] {
        try validate()
        guard fragment == nil else { throw WireError.malformed }
        if encodedSize <= maximum { return [self] }
        guard maximum > 44 else { throw WireError.tooLarge }
        let count = maximum - 44
        return stride(from: 0, to: body.count, by: count).map { offset in
            var part = self
            part.fragment = Fragment(identity: identity, total: UInt32(body.count), offset: UInt32(offset))
            part.body = Data(body.dropFirst(offset).prefix(count))
            return part
        }
    }
}

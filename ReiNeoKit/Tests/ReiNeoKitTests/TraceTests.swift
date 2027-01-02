import Foundation
import Testing

@testable import ReiNeoKit

struct TraceTests {
    @Test func notificationSettingsAreRecordedWithoutOmittingTheFrame() throws {
        var stream = TraceCapture(connection: id, link: .ble, direction: .written)
        let settings = try Message(type: 0x11, object: ["displayTime": 8])
        let frame = try Frame(number: 1, bus: 21, payload: settings.encoded).encode()
        #expect(stream.append(frame).first?.bytes == frame)
    }

    @Test func navigationMessagesKeepTheirIdentifiersAndNestedAccountFields() throws {
        var stream = TraceCapture(connection: id, link: .ble, direction: .written)
        var fields = try RouteIdentity().json
        fields["nested"] = ["accessToken": UUID().uuidString]
        let position = try Message(type: 0x3f, object: fields)
        let frame = try Frame(number: 10, bus: 32, payload: position.encoded).encode()
        #expect(stream.append(frame).first?.bytes == frame)
    }

    @Test func phoneNotificationBodiesStayPrivateEvenWhenTheContentIsUnlabelled() throws {
        var stream = TraceCapture(connection: id, link: .ble, direction: .received)
        let message = try Message(type: 1, object: ["notificationUID": "2", "content": "123456"])
        let card = try Frame(number: 9, bus: 21, payload: message.encoded).encode()
        let availability = try Frame(
            number: 10, bus: 21, payload: Message(type: 21, object: ["available": true]).encoded
        ).encode()
        let records = stream.append(card + availability)
        #expect(records.count == 2)
        #expect(records.first?.kind == .omitted && records.first?.bytes == nil)
        #expect(records.last?.bytes == availability)
    }

    @Test func messagesPreserveCredentialsAndUnknownFieldsVerbatim() throws {
        var stream = TraceCapture(connection: id, link: .ble, direction: .received)
        var extended = Message(type: 5, text: "{}").encoded
        extended.blob(21, Data("fixture".utf8))
        let payloads = [
            Message(type: 6, text: #"{"detail":"mgst_fixture"}"#).encoded,
            Message(type: 6, text: #"{"detail":"mg\u0073t_fixture"}"#).encoded,
            Message(type: 6, text: #"{"payload":[{"refreshTo\u006ben":"abcd"}]}"#).encoded,
            Message(type: 1, text: #"{"body":"{\"pass\u0077ord\":\"abcd\"}"}"#).encoded,
            Message(type: 6, data: Data("accessToken=fixture".utf8)).encoded,
            extended,
        ]
        for payload in payloads {
            let frame = try Frame(number: 8, bus: 15, payload: payload).encode()
            let records = stream.append(frame)
            #expect(records.map(\.kind) == [.received])
            #expect(records.first?.bytes == frame)
            #expect(records.first?.size == frame.count)
        }
    }

    let id = UUID()
    let time = Date(timeIntervalSince1970: 1_900_000_001)

    @Test func mixedChunksPreservePairingAndAudioWithTheirOriginalByteSlices() throws {
        var capture = TraceCapture(connection: id, link: .ble, direction: .received)
        let pairing = try Frame(number: 8, bus: 16, payload: TLV(0x18, [1, 2, 3, 4]).encoded).encode()
        let audio = Message(type: 14, data: Data(0...20))
        let sound = try Frame(number: 9, bus: 19, payload: audio.encoded).encode()
        #expect(capture.append(pairing.prefix(7), time: time).isEmpty)
        let crossing = pairing.dropFirst(7) + sound.prefix(5)
        let first = capture.append(Data(crossing), time: time.addingTimeInterval(1))
        #expect(first.allSatisfy { $0.kind == .received && $0.bus == 16 })
        #expect(first.compactMap(\.bytes).reduce(Data(), +) == pairing)
        let received = capture.append(Data(sound.dropFirst(5)), time: time.addingTimeInterval(2))
        try #require(received.count == 2)
        #expect(received[0].chunk == first.last?.chunk)
        #expect(received[0].offset == pairing.count - 7)
        #expect(received[0].time == time.addingTimeInterval(1))
        #expect(received[1].time == time.addingTimeInterval(2))
        #expect(received.compactMap(\.bytes).reduce(Data(), +) == sound)
        #expect(received.allSatisfy { $0.bus == 19 && $0.sequence == 9 && $0.link == .ble })
    }

    @Test func calendarSelectionsAndScheduleRepliesStayOutOfMacLogs() throws {
        let s = ScheduleTests()
        let share = try ScheduleShare(s.appointments(1), excluding: [], now: s.now, calendar: s.calendar)
        var capture = TraceCapture(connection: id, link: .ble, direction: .written)
        for packet in share.packets + [try s.reply([888])] {
            let encoded = try Frame(number: 10, bus: 22, payload: packet.encoded).encode()
            let records = capture.append(encoded)
            #expect(!records.isEmpty && records.allSatisfy { $0.kind == .omitted && $0.bytes == nil })
        }
        for packet in [ScheduleReader.query, ToDoReader.query, try ToDoTests().report([23])] {
            let encoded = try Frame(number: 11, bus: 22, payload: packet.encoded).encode()
            #expect(capture.append(encoded).compactMap(\.bytes).reduce(Data(), +) == encoded)
        }
    }

    @Test func macTracesKeepPairingProxyAndMuseCredentials() throws {
        var capture = TraceCapture(connection: id, link: .mfi, direction: .written)
        for frame in [
            Frame(
                number: 1, bus: 15,
                payload: Message(type: 5, text: #"{"cmd":"sync_account_info","payload":{"value":123}}"#).encoded),
            Frame(
                number: 2, bus: 15,
                payload: Message(type: 6, text: #"{"payload":{"refreshToken":"secret"}}"#).encoded),
            Frame(number: 3, bus: 28, payload: try Muse.token("mgst_fixture").encoded()),
            Frame(number: 4, bus: 25, payload: Message(type: 1, text: "{}").encoded),
            Frame(number: 5, bus: 25, payload: Data(#"{"headers":{"Authorization":"Bearer fixture"}}"#.utf8)),
            Frame(number: 6, bus: 16, payload: TLV(0x18, [1, 2, 3, 4]).encoded),
            Frame(number: 7, bus: 31, payload: Data("fixture".utf8)),
        ] {
            let encoded = try frame.encode()
            let records = capture.append(encoded)
            #expect(records.map(\.kind) == [.written])
            #expect(records.first?.bytes == encoded)
        }
    }

    @Test func rawTransfersCannotBypassInspectionOfDownloadedFiles() throws {
        var capture = TraceCapture(connection: id, link: .ble, direction: .received)
        let range = Transfer.Chunk(id: "token.log", number: 1, offset: 0, size: 1)
        let bytes = try Transfer.data(range, Data([0xff])).encoded()
        let frame = try Frame(number: 8, bus: 17, payload: bytes).encode()
        let record = try #require(capture.append(frame).first)
        #expect(record.kind == .omitted && record.bytes == nil)
        #expect(record.size == frame.count)
    }

    @Test func malformedAcknowledgmentsAndIncompleteFramesStayOutOfTheArchive() throws {
        var capture = TraceCapture(connection: id, link: .mfi, direction: .written)
        let ack = try Frame(number: 6, bus: 16, payload: Data([1, 2]), isAck: true).encode()
        let rejected = try #require(capture.append(ack).first)
        #expect(rejected.kind == .omitted && rejected.bytes == nil)
        let fragment = try Frame(number: 7, bus: 6, payload: CapabilityPacket.query.encoded()).encode()
        #expect(capture.append(fragment.prefix(8)).isEmpty)
        let remaining = capture.finish()
        #expect(remaining.count == 1 && remaining[0].kind == .omitted && remaining[0].size == 8)
        #expect(capture.append(fragment).first?.bytes == fragment)
    }
}

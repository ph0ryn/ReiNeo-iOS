import Foundation
import Testing

@testable import ReiNeoKit

struct TraceTests {
    @Test func navigationRouteUUIDsAreNotAccountCredentialsAndDoNotMaskNestedSecrets() throws {
        var stream = TraceCapture(connection: id, link: .ble, direction: .written)
        let route = try RouteIdentity()
        let position = try Message(type: 0x3f, object: route.json)
        let safe = try Frame(number: 10, bus: 32, payload: position.encoded).encode()
        #expect(stream.append(safe).first?.bytes == safe)
        var fields = route.json
        fields["nested"] = ["accessToken": UUID().uuidString]
        let unsafe = try Message(type: 0x3f, object: fields)
        for (bus, message) in [(32, unsafe), (15, position), (32, try Message(type: 1, object: route.json))] {
            let frame = try Frame(number: 11, bus: UInt8(bus), payload: message.encoded).encode()
            #expect(stream.append(frame).first?.kind == .omitted)
        }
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

    @Test func aBareMuseCredentialNeverReachesADiagnosticRecord() throws {
        var stream = TraceCapture(connection: id, link: .ble, direction: .received)
        for value in [#"{"detail":"mgst_not-for-export"}"#, #"{"detail":"mg\u0073t_not-for-export"}"#] {
            let payload = Message(type: 6, text: value).encoded
            let frame = try Frame(number: 8, bus: 15, payload: payload).encode()
            let records = stream.append(frame)
            #expect(records.count == 1 && records[0].kind == .omitted && records[0].bytes == nil)
            #expect(records.first?.size == frame.count)
        }
    }

    @Test func escapedAndOpaqueCredentialsAreOmittedEvenWhenTheEnvelopeIsValid() throws {
        var stream = TraceCapture(connection: id, link: .ble, direction: .received)
        let message = Message(type: 6, text: #"{"payload":[{"refreshTo\u006ben":"abcd"}]}"#)
        var extended = Message(type: 5, text: "{}").encoded
        extended.blob(21, Data("private".utf8))
        let extra = Message(type: 1, text: #"{"body":"{\"pass\u0077ord\":\"abcd\"}"}"#)
        for payload in [message.encoded, extended, extra.encoded] {
            let records = try stream.append(Frame(number: 8, bus: 15, payload: payload).encode())
            #expect(records.count == 1 && records[0].kind == .omitted && records[0].bytes == nil)
        }
    }

    let id = UUID()
    let time = Date(timeIntervalSince1970: 1_900_000_001)

    @Test func mixedChunksExcludeAuthenticationAndRetainTheOriginalByteSlices() throws {
        var capture = TraceCapture(connection: id, link: .ble, direction: .received)
        let privateFrame = try Frame(number: 8, bus: 16, payload: TLV(0x18, [1, 2, 3, 4]).encoded).encode()
        let audio = Message(type: 14, data: Data(0...20))
        let clear = try Frame(number: 9, bus: 19, payload: audio.encoded).encode()
        #expect(capture.append(privateFrame.prefix(7), time: time).isEmpty)
        let crossing = privateFrame.dropFirst(7) + clear.prefix(5)
        let hidden = capture.append(Data(crossing), time: time.addingTimeInterval(1))
        #expect(hidden.allSatisfy { $0.kind == .omitted && $0.bytes == nil })
        #expect(hidden.compactMap(\.size).reduce(0, +) == privateFrame.count)
        let received = capture.append(Data(clear.dropFirst(5)), time: time.addingTimeInterval(2))
        try #require(received.count == 2)
        #expect(received[0].chunk == hidden.last?.chunk)
        #expect(received[0].offset == privateFrame.count - 7)
        #expect(received[0].time == time.addingTimeInterval(1))
        #expect(received[1].time == time.addingTimeInterval(2))
        #expect(received.compactMap(\.bytes).reduce(Data(), +) == clear)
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

    @Test func unknownFramesAndSensitiveMessagesNeverReachTheArchive() throws {
        var capture = TraceCapture(connection: id, link: .mfi, direction: .written)
        for frame in [
            Frame(
                number: 1, bus: 15,
                payload: Message(type: 5, text: #"{"cmd":"sync_account_info","payload":{"value":123}}"#).encoded),
            Frame(
                number: 2, bus: 15,
                payload: Message(type: 6, text: #"{"payload":{"refreshToken":"secret"}}"#).encoded),
            Frame(number: 3, bus: 28, payload: try Muse.token("mgst_do-not-export").encoded()),
            Frame(number: 4, bus: 25, payload: Message(type: 1, text: "{}").encoded),
            Frame(number: 5, bus: 31, payload: Data("secret".utf8)),
            Frame(number: 6, bus: 16, payload: Data([1, 2]), isAck: true),
        ] {
            let records = try capture.append(frame.encode())
            #expect(!records.isEmpty && records.allSatisfy { $0.kind == .omitted && $0.bytes == nil })
        }
        let fragment = try Frame(number: 7, bus: 6, payload: CapabilityPacket.query.encoded()).encode()
        #expect(capture.append(fragment.prefix(8)).isEmpty)
        let remaining = capture.finish()
        #expect(remaining.count == 1 && remaining[0].kind == .omitted && remaining[0].size == 8)
        #expect(capture.append(fragment).first?.bytes == fragment)
    }
}

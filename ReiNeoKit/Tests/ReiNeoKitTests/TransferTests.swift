import Foundation
import Testing

@testable import ReiNeoKit

struct TransferTests {
    @Test func finalResponseCanUseOneOnlyForTheExactLastRange() throws {
        var receiver = try FileReceiver(info, chunkSize: 4)
        let wrong = Transfer.Chunk(id: "abc", number: 1, offset: 0, size: 4)
        #expect(throws: WireError.self) { try receiver.receive(wrong, bytes: hello.prefix(4)) }
        _ = try receiver.receive(.init(id: "abc", number: 0, offset: 0, size: 4), bytes: hello.prefix(4))
        let other = Transfer.Chunk(id: "abc", number: 2, offset: 4, size: 1)
        #expect(throws: WireError.self) { try receiver.receive(other, bytes: hello.suffix(1)) }
        let last = Transfer.Chunk(id: "abc", number: 1, offset: 4, size: 1)
        #expect(try receiver.receive(last, bytes: hello.suffix(1)) == .done("abc", error: nil))
        #expect(receiver.verified == hello)
    }

    let hello = Data("hello".utf8)
    var info: Transfer.Info {
        .init(id: "abc", name: "example.txt", size: 5, md5: "5D41402ABC4B2A76B9719D911017C592", bus: 11)
    }

    @Test func transfersHaveOnePayloadAndUseTheRightOuterBus() throws {
        let chunk = Transfer.Chunk(id: "abc", number: 513, offset: 4_294_967_297, size: 5)
        let transfers: [Transfer] = [
            .offer(info), .ack("abc"), .request(chunk), .data(chunk, hello),
            .done("abc", error: nil), .done("abc", error: "failed"), .cancel("abc", "cancelled"),
        ]
        for operation in transfers {
            let bytes = try operation.encoded()
            for bus: UInt8 in [17, 18] {
                #expect(try Payload(bus: bus, bytes: bytes) == .transfer(bus, operation))
            }
        }
        let ack = try Transfer.ack("abc").encoded()
        #expect(ack == Data([18, 5, 10, 3, 97, 98, 99]))
        #expect(throws: WireError.self) { try Transfer(decoding: ack + ack) }
        #expect(throws: WireError.self) { try Transfer(decoding: Data()) }
        #expect(throws: WireError.self) { try Transfer.data(chunk, Data([1])).encoded() }
    }

    @Test func acceptsOnlyTheRequestedRangeAndChecksTheDigest() throws {
        var receiver = try FileReceiver(info, chunkSize: 4)
        let first = Transfer.Chunk(id: "abc", number: 0, offset: 0, size: 4)
        #expect(receiver.next == .request(first))
        let last = Transfer.Chunk(id: "abc", number: 0, offset: 4, size: 1)
        #expect(throws: WireError.self) { try receiver.receive(last, bytes: Data([111])) }
        #expect(try receiver.receive(first, bytes: hello.prefix(4)) == .request(last))
        #expect(try receiver.receive(first, bytes: hello.prefix(4)) == .request(last))
        #expect(try receiver.receive(last, bytes: Data([111])) == .done("abc", error: nil))
        #expect(receiver.verified == hello)

        var corrupted = try FileReceiver(info)
        let all = Transfer.Chunk(id: "abc", number: 0, offset: 0, size: 5)
        #expect(try corrupted.receive(all, bytes: Data(count: 5)) == .done("abc", error: "file md5 check failed"))
        #expect(corrupted.verified == nil)
    }

    @Test func senderClampsOnlyAtEndOfFile() throws {
        let sender = try FileSender(id: "abc", filename: "example.txt", bus: 17, data: hello)
        let request = Transfer.Chunk(id: "abc", number: 103, offset: 4, size: 4096)
        let response = Transfer.Chunk(id: "abc", number: 103, offset: 4, size: 1)
        #expect(try sender.answer(request) == .data(response, Data([111])))
        #expect(throws: WireError.self) {
            try sender.answer(.init(id: "xyz", number: 0, offset: 0, size: 5))
        }
        #expect(throws: WireError.self) {
            try sender.answer(.init(id: "abc", number: 0, offset: .max, size: 1))
        }
    }
}

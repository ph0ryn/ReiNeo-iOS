import Foundation
import Testing

@testable import ReiNeoKit

private extension GlassesRuntime {
    var hasVoiceJobs: Bool { !voices.isEmpty }
}

struct OfficeBuddyTests {
    @Test func anUnlinkedReplyNeverInventsARequestSessionOrTaskIdentifier() throws {
        let query = try Message(type: 3, object: ["listMode": 22, "requestId": -1])
        let result = try OfficeBuddy.response(to: query)
        let list = try #require(result).object()
        #expect(list.integer("listMode") == 1)
        #expect(list["requestId"] == nil)
        let create = try OfficeBuddy.response(to: Message(type: 4, object: [:]))
        let receipt = try #require(create).object()
        #expect(receipt.integer("error") == 6)
        #expect(receipt["sessionId"] == nil && receipt["eventId"] == nil)
        let invalid = try OfficeBuddy.response(to: Message(type: 3, object: ["eventId": true]))
        #expect(try invalid?.object().integer("error") == 9)
        #expect(throws: WireError.malformed) { try OfficeBuddy.response(to: Message(type: 8)) }
        #expect(throws: WireError.malformed) { try OfficeBuddy.response(to: Message(type: 7, object: [:])) }
        #expect(throws: WireError.unsupported) { try OfficeBuddy.response(to: Message(type: 1, object: [:])) }
    }

    @Test func inputIsNeverForwardedAndAnAcknowledgmentDoesNotCauseAReplyLoop() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        let packets = [
            try Message(type: 4, object: ["sessionId": 17, "eventId": "12"]),
            try Message(type: 5, object: ["sessionId": 17, "control": 1]),
            Message(type: 8, data: Data([4, 5, 6])),
            try Message(type: 5, object: ["sessionId": 17, "control": 0]),
            try Message(type: 16, object: ["error": 9, "eventId": "12", "sessionId": 17]),
            try Message(type: 7, object: ["eventId": "12", "turnId": "turn", "text": "会議の準備"]),
            try Message(type: 7, object: ["sessionId": 18, "text": "?"]),
        ]
        for packet in packets { try await g.receive(27, packet.encoded) }
        let replies = try await g.messages(on: 27)
        #expect(replies.map(\.type) == [16, 6, 2, 16])
        let bodies = try replies.map { try $0.object() }
        #expect(bodies.map { $0.integer("error") } == [6, 6, 6, 11])
        try #require(bodies.count == 4)
        #expect(bodies[0]["eventId"] as? String == "12")
        #expect(bodies[1].integer("sessionId") == 17)
        #expect(bodies[1].flag("final") == true)
        #expect(bodies[1]["text"] as? String == "")
        #expect(bodies[2]["turnId"] as? String == "turn")
        #expect(replies.allSatisfy { $0.data.isEmpty && !$0.text.contains("会議の準備") })
        #expect(await !g.runtime.hasVoiceJobs)
    }

    @Test func directRequestsDoNotAnnounceAnUnavailableTaskServiceOrReturnAnEmptySuccess() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        #expect(await g.runtime.appCapabilities["app.workpal.main"] == nil)
        let next = try Message(type: 3, object: ["listMode": 2, "requestId": 53, "eventId": " "])
        try await g.receive(27, next.encoded)
        let replies = try await g.messages(on: 27)
        #expect(replies.map(\.type) == [1])
        let list = try #require(replies.first).object()
        #expect(list.integer("error") == 6)
        #expect(list.integer("requestId") == 53)
        #expect(list.integer("listMode") == 2)
        #expect(list.flag("hasMore") == false)
        #expect((list["tasks"] as? [Any])?.isEmpty == true)
    }

    @Test func taskDetailAndInvalidIdentifiersHaveDifferentFailureEnvelopesOnMFi() async throws {
        let g = ConnectedGlasses()
        try await g.connect()
        await g.runtime.handle(.accessory(g.id, .connected("test")))
        for id in ["0045", "not-an-id", "-1", "0"] {
            try await g.receive(27, Message(type: 3, object: ["eventId": id]).encoded, on: .mfi)
        }
        let replies = try await g.messages(on: 27, link: .mfi)
        #expect(replies.map(\.type) == [2, 16, 16, 16])
        #expect(try replies.first?.object()["eventId"] as? String == "45")
        #expect(try replies.first?.object().integer("status") == 4)
        #expect(try replies.dropFirst().allSatisfy { try $0.object().integer("error") == 9 })
        #expect(try await g.messages(on: 27).isEmpty)
    }
}

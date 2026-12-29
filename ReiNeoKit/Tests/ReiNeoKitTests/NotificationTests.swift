import Foundation
import Testing

@testable import ReiNeoKit

struct NotificationTests {
    @Test func permissionAndAvailabilityBelongToTheCurrentGlassesConnection() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.handle(.ancs(glasses.id, false))
        await runtime.checkNotifications()
        let channel = await runtime.state.notifications
        let id = try #require(channel.pending)
        try await glasses.receive(21, Message(type: 21, object: ["requestId": id, "available": true]).encoded)
        #expect(await runtime.state.notifications.availability == true)
        #expect(await runtime.state.ancs == false)
        try await glasses.receive(21, NotificationChannel.display(false).encoded)
        #expect(await runtime.state.notifications.reportedSwitch == false)
        await runtime.handle(.closed(glasses.id, "Disconnected"))
        #expect(await runtime.state.notifications.availability == nil)
        #expect(await runtime.state.notifications.reportedSwitch == nil)
        #expect(await runtime.state.ancs == nil)
    }

    @Test func onlyCurrentRepliesChangeAvailabilityAndTimeoutStaysUnknown() throws {
        var channel = NotificationChannel()
        let first = try channel.query()
        let firstID = try #require(first.object()["requestId"] as? String)
        #expect(first.type == 0x14 && Int(firstID) != nil)
        channel.timeout(firstID)
        #expect(channel.availability == nil)
        let second = try channel.query()
        let secondID = try #require(second.object()["requestId"] as? String)
        #expect(firstID != secondID)
        try channel.accept(Message(type: 21, object: ["available": false, "requestId": firstID]))
        #expect(channel.availability == nil)
        try channel.accept(Message(type: 21, object: ["available": true, "requestId": secondID]))
        #expect(channel.availability == true)
        #expect(channel.pending == nil)
        try channel.accept(Message(type: 21, object: ["available": false, "requestId": secondID]))
        #expect(channel.availability == true)
        _ = try channel.query()
        try channel.accept(Message(type: 21, object: ["available": false]))
        #expect(channel.availability == false)
        #expect(channel.pending == nil)
    }

    @Test func displayStateOnlyMatchesTheCurrentTestCard() throws {
        var channel = NotificationChannel()
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let toggle = try NotificationChannel.display(true)
        #expect(toggle.type == 0x12)
        #expect(try toggle.object()["notification"] as? Bool == true)
        let request = try channel.test(at: at)
        let json = try request.object()
        #expect(request.type == 2 && json["type"] as? Int == 1)
        #expect(json["timestamp"] as? String == "1800000000000")
        let id = try #require(json["notificationUID"] as? String)
        #expect(Int(id) != nil)
        try channel.accept(Message(type: 3, object: ["notificationUID": "", "state": 1]))
        try channel.accept(Message(type: 3, object: ["notificationUID": "wrong", "state": 1]))
        #expect(channel.delivery == .sent)
        try channel.accept(Message(type: 3, object: ["notificationUID": id, "state": 3]))
        #expect(channel.delivery == .focus)
    }
}

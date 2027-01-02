import Foundation
import Testing

@testable import ReiNeoKit

struct NotificationTests {
    private let suite = "ReiNeoTests.Notifications." + UUID().uuidString

    private func makeRuntime() throws -> GlassesRuntime {
        let defaults = try #require(UserDefaults(suiteName: suite))
        return GlassesRuntime(voice: SpeechService().client, defaults: defaults)
    }

    private func clean() { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private func settings(_ enabled: Bool, mode: Int = 0, seconds: Int = 5) throws -> Message {
        try Message(
            type: 0x11,
            object: [
                "notification": enabled, "callNotification": false, "avoidDuplicate": false,
                "displayTimeMode": mode, "displayTime": seconds, "intervalTime": 2, "filterUID": [String](),
            ])
    }

    @Test func displayChoiceSyncsOncePerAuthenticatedConnection() async throws {
        defer { clean() }
        let runtime = try makeRuntime()
        let glasses = ConnectedGlasses(runtime: runtime)
        try await glasses.open()
        #expect(try await glasses.messages(on: 21).isEmpty)
        try await glasses.authenticate()
        #expect(await !runtime.state.notificationDisplayEnabled)
        #expect(try await glasses.messages(on: 21) == [settings(false)])
        await runtime.refresh()
        #expect(try await glasses.messages(on: 21).isEmpty)

        await runtime.requestNotificationDisplay(true)
        #expect(await runtime.state.notificationDisplayEnabled)
        #expect(try await makeRuntime().state.notificationDisplayEnabled)
        await runtime.handle(.closed(glasses.id, "Disconnected"))
        await runtime.requestNotificationDisplay(false)
        #expect(await runtime.state.notificationDisplayEnabled)

        let next = ConnectedGlasses(runtime: runtime, peer: glasses.peer)
        try await next.connect()
        #expect(await runtime.state.notificationDisplayEnabled)
        #expect(try await next.messages(on: 21) == [settings(true)])
        await runtime.requestNotificationDisplay(false)
        #expect(await !runtime.state.notificationDisplayEnabled)
        #expect(try await !makeRuntime().state.notificationDisplayEnabled)
    }

    @Test func initialSyncIncludesDisplayReportsQueuedBeforeAuthentication() async throws {
        defer { clean() }
        let glasses = try ConnectedGlasses(runtime: makeRuntime())
        try await glasses.open()
        try await glasses.receive(21, NotificationChannel.display(true).encoded)
        try await glasses.authenticate()
        #expect(try await glasses.messages(on: 21) == [settings(true)])
    }

    @Test func durationChangesSyncOnlyNewValuesAndKeepTheFixedTimeAcrossModes() async throws {
        defer { clean() }
        let runtime = try makeRuntime()
        let glasses = ConnectedGlasses(runtime: runtime)
        try await glasses.connect()
        #expect(try await glasses.messages(on: 21) == [settings(false)])
        try await glasses.receive(21, NotificationChannel.display(true).encoded)
        await runtime.setNotificationFixedDuration(.eight)
        await runtime.setNotificationFixedDuration(.eight)
        #expect(try await glasses.messages(on: 21) == [settings(true, seconds: 8)])
        await runtime.setNotificationDisplayMode(.dynamic)
        await runtime.setNotificationDisplayMode(.dynamic)
        #expect(try await glasses.messages(on: 21) == [settings(true, mode: 1, seconds: 8)])
        let saved = try await makeRuntime().state
        #expect(saved.notificationDisplayMode == .dynamic)
        #expect(saved.notificationFixedDuration == .eight)

        await runtime.setNotificationDisplayMode(.fixed)
        #expect(try await glasses.messages(on: 21) == [settings(true, seconds: 8)])
        try await glasses.receive(21, NotificationChannel.display(false).encoded)
        await runtime.handle(.closed(glasses.id, "Disconnected"))
        let next = ConnectedGlasses(runtime: runtime, peer: glasses.peer)
        try await next.connect()
        #expect(try await next.messages(on: 21) == [settings(false, seconds: 8)])
    }

    @Test func incomingSettingsDoNotChangeTheSavedDisplayOrDuration() async throws {
        defer { clean() }
        let runtime = try makeRuntime()
        let glasses = ConnectedGlasses(runtime: runtime)
        try await glasses.connect()
        _ = try await glasses.messages(on: 21)
        try await glasses.receive(21, settings(true, mode: 1, seconds: 10).encoded)
        #expect(await !runtime.state.notificationDisplayEnabled)
        #expect(await runtime.state.notificationDisplayMode == .fixed)
        #expect(await runtime.state.notificationFixedDuration == .five)
        #expect(try await glasses.messages(on: 21).isEmpty)
    }

    @Test func disconnectedDurationChangesAreIgnored() async throws {
        defer { clean() }
        let runtime = try makeRuntime()
        let glasses = ConnectedGlasses(runtime: runtime)
        try await glasses.connect()
        await runtime.setNotificationFixedDuration(.ten)
        await runtime.setNotificationDisplayMode(.dynamic)
        _ = try await glasses.messages(on: 21)
        await runtime.handle(.closed(glasses.id, "Disconnected"))
        await runtime.setNotificationDisplayMode(.fixed)
        await runtime.setNotificationFixedDuration(.five)
        #expect(try await glasses.messages(on: 21).isEmpty)
        #expect(await runtime.state.notificationDisplayMode == .dynamic)
        #expect(await runtime.state.notificationFixedDuration == .ten)
        let next = try ConnectedGlasses(runtime: makeRuntime())
        try await next.connect()
        #expect(try await next.messages(on: 21) == [settings(false, mode: 1, seconds: 10)])
    }

    @Test func invalidSavedDurationUsesFiveSecondsEvenInDynamicMode() async throws {
        defer { clean() }
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(1, forKey: GlassesRuntime.notificationDisplayModeKey)
        defaults.set(7, forKey: GlassesRuntime.notificationFixedDurationKey)
        let glasses = try ConnectedGlasses(runtime: makeRuntime())
        #expect(await glasses.runtime.state.notificationFixedDuration == .five)
        try await glasses.connect()
        #expect(try await glasses.messages(on: 21) == [settings(false, mode: 1)])
    }

    @Test func glassesCanChangeTheSavedDisplayChoiceWithoutAskingForPermission() async throws {
        defer { clean() }
        let runtime = try makeRuntime()
        let glasses = ConnectedGlasses(runtime: runtime)
        try await glasses.connect()
        await runtime.handle(.ancs(glasses.id, false))
        await runtime.checkNotifications()
        for enabled in [true, false] {
            try await glasses.receive(21, NotificationChannel.display(enabled).encoded)
            #expect(await runtime.state.notificationDisplayEnabled == enabled)
            #expect(try await makeRuntime().state.notificationDisplayEnabled == enabled)
            #expect(await permissionCommands(runtime).requests.isEmpty)
        }
    }

    @Test func sharingIsCheckedOnlyAfterAuthentication() async throws {
        let g = ConnectedGlasses()
        try await g.open()
        #expect(await permissionCommands(g.runtime).reads.isEmpty)
        try await g.authenticate()
        #expect(await permissionCommands(g.runtime).reads == [g.id])
    }

    private func permissionCommands(_ runtime: GlassesRuntime) async -> (reads: [UUID], requests: [UUID]) {
        await runtime.request(.stopScan)
        var reads: [UUID] = []
        var requests: [UUID] = []
        for await command in runtime.output {
            if case .stopScan = command { break }
            if case .readANCS(let id) = command { reads.append(id) }
            if case .requestANCS(let id) = command { requests.append(id) }
        }
        return (reads, requests)
    }

    @Test func onlyEnablingDisplayAsksIPhoneForMissingSharingPermission() async throws {
        defer { clean() }
        let glasses = try ConnectedGlasses(runtime: makeRuntime())
        let runtime = glasses.runtime
        try await glasses.connect()
        await runtime.handle(.ancs(glasses.id, false))
        await runtime.checkNotifications()
        await runtime.requestNotificationDisplay(false)
        #expect(await permissionCommands(runtime).requests.isEmpty)

        await runtime.requestNotificationDisplay(true)
        #expect(await permissionCommands(runtime).requests == [glasses.id])
        #expect(await runtime.state.ancs == false)
        #expect(await runtime.state.connection.ready)

        await runtime.handle(.ancs(glasses.id, true))
        await runtime.requestNotificationDisplay(true)
        #expect(await permissionCommands(runtime).requests.isEmpty)
        await runtime.handle(.closed(glasses.id, "Disconnected"))
        await runtime.requestNotificationDisplay(true)
        #expect(await permissionCommands(runtime).requests.isEmpty)
    }

    @Test func checkingAvailabilityReadsSharingPermissionForTheCurrentConnection() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        _ = try await glasses.messages(on: 21)
        await runtime.checkNotifications()
        let commands = await permissionCommands(runtime)
        #expect(commands.reads == [glasses.id])
        #expect(commands.requests.isEmpty)
    }

    @Test func aSharingRequestFailureIsReportedOnlyForTheCurrentConnectionAndKeepsItOpen() async throws {
        defer { clean() }
        let glasses = try ConnectedGlasses(runtime: makeRuntime())
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.requestNotificationDisplay(true)
        #expect(await permissionCommands(runtime).requests == [glasses.id])
        await runtime.handle(.ancsRequestFailed(UUID(), "Previous connection"))
        #expect(await runtime.state.issue == nil)
        await runtime.handle(.ancsRequestFailed(glasses.id, "Sharing unavailable"))
        #expect(await runtime.state.issue == "Sharing unavailable")
        #expect(await runtime.state.ancs == nil)
        #expect(await runtime.state.connection.ready)
    }

    @Test(arguments: [true, false])
    func changingDisplayRechecksTheServiceWithoutGrantingPermission(_ enabled: Bool) async throws {
        defer { clean() }
        let glasses = try ConnectedGlasses(runtime: makeRuntime())
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.handle(.ancs(glasses.id, false))
        await runtime.checkNotifications()
        let previous = try #require(await runtime.state.notifications.pending)
        try await glasses.receive(21, Message(type: 0x15, object: ["requestId": previous, "available": false]).encoded)
        #expect(await runtime.state.notifications.availability == false)

        _ = try await glasses.messages(on: 21)
        await runtime.requestNotificationDisplay(enabled)
        let state = await runtime.state
        #expect(state.notificationDisplayEnabled == enabled)
        #expect(state.ancs == false)
        #expect(state.notifications.availability == nil)
        let current = try #require(state.notifications.pending)
        #expect(current != previous)
        let messages = try await glasses.messages(on: 21)
        #expect(messages.count == 2)
        #expect(try messages.contains(NotificationChannel.display(enabled)))
        #expect(try messages.contains(Message(type: 0x14, object: ["requestId": current])))
        try await glasses.receive(21, Message(type: 0x15, object: ["requestId": current, "available": true]).encoded)
        #expect(await runtime.state.notifications.availability == true)
        #expect(await runtime.state.ancs == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aTimedOutCheckDoesNotLoseTheRefreshRequestedByEnable() async throws {
        defer { clean() }
        let glasses = try ConnectedGlasses(runtime: makeRuntime())
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.checkNotifications()
        let first = try #require(await runtime.state.notifications.pending)
        await runtime.requestNotificationDisplay(true)
        for await state in await runtime.updates() where state.notifications.pending != first {
            let current = try #require(state.notifications.pending)
            #expect(state.notifications.availability == nil)
            try await glasses.receive(21, Message(type: 0x15, object: ["requestId": current, "available": false]).encoded)
            #expect(await runtime.state.notifications.availability == false)
            #expect(await runtime.state.notifications.pending == nil)
            break
        }
    }

    @Test func permissionChangesInvalidateTheServiceResultOnlyForTheCurrentConnection() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.handle(.ancs(glasses.id, false))
        await runtime.checkNotifications()
        try await glasses.receive(21, Message(type: 0x15, object: ["available": false]).encoded)

        await runtime.handle(.ancs(UUID(), true))
        await runtime.handle(.ancs(glasses.id, false))
        #expect(await runtime.state.ancs == false)
        #expect(await runtime.state.notifications.availability == false)
        await runtime.handle(.ancs(glasses.id, true))
        #expect(await runtime.state.ancs == true)
        #expect(await runtime.state.notifications.availability == nil)
        try #require(await runtime.state.notifications.pending != nil)
        try await glasses.receive(21, Message(type: 0x15, object: ["available": true]).encoded)
        #expect(await runtime.state.notifications.availability == true)
    }

    @Test(arguments: [true, false])
    func aRestoredPermissionRechecksAnEarlierServiceResultWithoutAskingAgain(_ available: Bool) async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.checkNotifications()
        try await glasses.receive(21, Message(type: 0x15, object: ["available": false]).encoded)
        #expect(await runtime.state.ancs == nil)
        #expect(await runtime.state.notifications.availability == false)

        await runtime.handle(.ancs(glasses.id, true))
        #expect(await runtime.state.notifications.availability == nil)
        try #require(await runtime.state.notifications.pending != nil)
        #expect(await permissionCommands(runtime).requests.isEmpty)
        try await glasses.receive(21, Message(type: 0x15, object: ["available": available]).encoded)
        #expect(await runtime.state.ancs == true)
        #expect(await runtime.state.notifications.availability == available)
        #expect(await runtime.state.notifications.pending == nil)
    }

    @Test func anEarlierReplyWithoutAnIDCannotFinishTheCheckAfterEnable() async throws {
        defer { clean() }
        let glasses = try ConnectedGlasses(runtime: makeRuntime())
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.handle(.ancs(glasses.id, false))
        await runtime.checkNotifications()
        let first = try #require(await runtime.state.notifications.pending)
        await runtime.requestNotificationDisplay(true)
        await runtime.handle(.ancs(glasses.id, true))
        try await glasses.receive(21, Message(type: 0x15, object: ["available": false]).encoded)
        #expect(await runtime.state.notifications.availability == nil)
        let second = try #require(await runtime.state.notifications.pending)
        #expect(second != first)
        try await glasses.receive(21, Message(type: 0x15, object: ["requestId": first, "available": false]).encoded)
        #expect(await runtime.state.notifications.pending == second)
        try await glasses.receive(21, Message(type: 0x15, object: ["available": true]).encoded)
        #expect(await runtime.state.notifications.availability == true)
        #expect(await runtime.state.notifications.pending == nil)
    }

    @Test func permissionAndAvailabilityBelongToTheCurrentGlassesConnection() async throws {
        defer { clean() }
        let glasses = try ConnectedGlasses(runtime: makeRuntime())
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
        #expect(await runtime.state.notificationDisplayEnabled == false)
        await runtime.handle(.closed(glasses.id, "Disconnected"))
        #expect(await runtime.state.notifications.availability == nil)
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
        _ = try channel.accept(Message(type: 21, object: ["available": false, "requestId": firstID]))
        #expect(channel.availability == nil)
        _ = try channel.accept(Message(type: 21, object: ["available": true, "requestId": secondID]))
        #expect(channel.availability == true)
        #expect(channel.pending == nil)
        _ = try channel.accept(Message(type: 21, object: ["available": false, "requestId": secondID]))
        #expect(channel.availability == true)
        _ = try channel.query()
        _ = try channel.accept(Message(type: 21, object: ["available": false]))
        #expect(channel.availability == false)
        #expect(channel.pending == nil)
    }

    @Test func onlyTheLatestTestReceiptCountsAndItDoesNotEnableForwarding() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.handle(.ancs(glasses.id, true))
        await runtime.checkNotifications()
        try await glasses.receive(21, Message(type: 0x15, object: ["available": false]).encoded)
        _ = try await glasses.frames(on: 21)

        await runtime.sendTestNotification()
        let first = try #require(try await glasses.frames(on: 21).first)
        await runtime.sendTestNotification()
        let second = try #require(try await glasses.frames(on: 21).first)
        await glasses.input(.bytes(.ble, try #require(first.acknowledgment).encode()))
        #expect(await runtime.state.notifications.delivery == .sent)
        await glasses.input(.bytes(.ble, try #require(second.acknowledgment).encode()))
        #expect(await runtime.state.notifications.delivery == .received)
        #expect(await runtime.state.notifications.availability == false)
        #expect(await runtime.state.ancs == true)
    }

    @Test func aLateReceiptIsIgnoredButDisplayReportsStillApply() async throws {
        var glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        _ = try await glasses.frames(on: 21)
        await runtime.sendTestNotification()
        let test = try #require(try await glasses.frames(on: 21).first)
        let id = try #require(try Message(decoding: test.payload).object()["notificationUID"] as? String)
        glasses.inputTime = .now.advanced(by: .seconds(6))
        await glasses.input(.bytes(.ble, try #require(test.acknowledgment).encode()))
        #expect(await runtime.state.notifications.delivery == .unconfirmed)
        try await glasses.receive(21, Message(type: 3, object: ["notificationUID": id, "state": 2]).encoded)
        #expect(await runtime.state.notifications.delivery == .notWorn)
    }

    @Test(.timeLimit(.minutes(1)))
    func aDisplayTestWithoutAReceiptStopsWaiting() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        await runtime.sendTestNotification()
        #expect(await runtime.state.notifications.delivery == .sent)
        for await state in await runtime.updates() where state.notifications.delivery != .sent {
            #expect(state.notifications.delivery == .unconfirmed)
            #expect(state.notifications.availability == nil)
            break
        }
    }

    @Test func aReceiptDoesNotReplaceTheGlassesDisplayReport() async throws {
        let glasses = ConnectedGlasses()
        try await glasses.connect()
        let runtime = glasses.runtime
        _ = try await glasses.frames(on: 21)
        await runtime.sendTestNotification()
        let test = try #require(try await glasses.frames(on: 21).first)
        let id = try #require(try Message(decoding: test.payload).object()["notificationUID"] as? String)
        try await glasses.receive(21, Message(type: 3, object: ["notificationUID": id, "state": 3]).encoded)
        await glasses.input(.bytes(.ble, try #require(test.acknowledgment).encode()))
        #expect(await runtime.state.notifications.delivery == .focus)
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
        _ = try channel.accept(Message(type: 3, object: ["notificationUID": "", "state": 1]))
        _ = try channel.accept(Message(type: 3, object: ["notificationUID": "wrong", "state": 1]))
        #expect(channel.delivery == .sent)
        _ = try channel.accept(Message(type: 3, object: ["notificationUID": id, "state": 3]))
        #expect(channel.delivery == .focus)
    }
}

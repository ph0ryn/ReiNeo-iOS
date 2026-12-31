import Foundation
import Testing

@testable import ReiNeoKit

struct NavigationRuntimeTests {
    let samples = NavigationHandshakeTests()

    func capable() async throws -> ConnectedGlasses {
        let g = ConnectedGlasses()
        try await g.connect()
        try await g.receive(6, CapabilityPacket.response("OK", ["small.navigation.main": "1.0.0.2"]).encoded())
        return g
    }

    func begin(_ g: ConnectedGlasses, route: WalkingRoute? = nil) async throws -> UUID {
        await g.runtime.setForeground(true)
        await g.runtime.startWalk(try route ?? samples.shape.path())
        let current = await g.runtime.state.navigation
        #expect(current.phase == .authorizing)
        let id = try #require(current.id)
        #expect(await requestedLocation(g, id: id, start: true))
        await g.runtime.handle(.location(id, .ready))
        let sent = try await g.messages(on: 32)
        #expect(sent.map(\.type) == [0x30])
        return id
    }

    func requestedLocation(_ g: ConnectedGlasses, id: UUID, start: Bool) async -> Bool {
        await g.runtime.request(.stopScan)
        var found = false
        for await command in g.runtime.output {
            if case .stopScan = command { break }
            if start, case .startLocation(id) = command { found = true }
            if !start, case .stopLocation(id) = command { found = true }
        }
        return found
    }

    func acceptProfiles(_ g: ConnectedGlasses, _ id: UUID) async throws {
        let query = try NavigationHandshake(
            identity: RouteIdentity(sid: id.uuidString), destination: "Test", locale: "en", region: "US")
        try await g.receive(32, samples.capabilities(query).encoded)
    }

    func offer(_ g: ConnectedGlasses, _ id: UUID) async throws -> [String: Any] {
        try await acceptProfiles(g, id)
        let packets = try await g.messages(on: 32)
        #expect(packets.map(\.type) == [1])
        return try #require(packets.first).object()
    }

    func guide(_ g: ConnectedGlasses, _ id: UUID) async throws -> [String: Any] {
        let body = try await offer(g, id)
        try await g.receive(32, Message(type: 2, object: body).encoded)
        try await g.receive(32, samples.ready(body).encoded)
        #expect(await g.runtime.state.navigation.phase == .guiding)
        return body
    }

    func requestTile(_ g: ConnectedGlasses, _ request: Message) async throws -> Message {
        try await g.receive(32, request.encoded)
        let replies = try await g.frames(on: 32) { frame in
            let response = try Message(decoding: frame.payload)
            return response.type == 0x68 || response.type == 0x6c
        }
        let response = try Message(decoding: #require(replies.last).payload)
        try #require(response.type == 0x68)
        return response
    }

    @Test func locationStartsOnlyForAnExplicitForegroundWalkWithCapableGlasses() async throws {
        let route = try samples.shape.path()
        let g = try await capable()
        #expect(await g.runtime.appCapabilities["app.navigation.main"] == "1.0.0.0")
        await g.runtime.startWalk(route)
        #expect(await g.runtime.state.navigation.id == nil)
        try await g.receive(6, CapabilityPacket.response("OK", [:]).encoded())
        await g.runtime.setForeground(true)
        await g.runtime.startWalk(route)
        #expect(await g.runtime.state.navigation.id == nil)
        try await g.receive(6, CapabilityPacket.response("OK", ["small.navigation.main": "1.0.0.0"]).encoded())
        await g.runtime.startWalk(route)
        let id = try #require(await g.runtime.state.navigation.id)
        await g.runtime.handle(.location(UUID(), .ready))
        #expect(try await g.messages(on: 32).isEmpty)
        await g.runtime.handle(.location(id, .unavailable("Location not permitted.")))
        #expect(await g.runtime.state.navigation.issue == "Location not permitted.")
        #expect(await requestedLocation(g, id: id, start: false))
        await g.runtime.handle(.location(id, .ready))
        #expect(try await g.messages(on: 32).isEmpty)
        #expect(await g.runtime.state.connection.ready)
    }

    @Test func backgroundGuidanceFollowsTheRouteThenReleasesLocationAndRejectsLateFixes() async throws {
        let g = try await capable()
        let id = try await begin(g)
        await g.runtime.setForeground(false)
        let path = try samples.shape.path()
        let fix = WalkingFix(point: path.points[0], time: .now, accuracy: 5)
        await g.runtime.handle(.location(id, .fix(fix)))
        #expect(try await g.messages(on: 32).isEmpty)
        _ = try await guide(g, id)
        let packets = try await g.messages(on: 32)
        #expect(packets.map(\.type) == [0x3c, 0x34, 0x3f, 0x33])
        #expect(try packets[1].object()["maneuver"] as? Int == WalkingTurn.left.rawValue)
        #expect(try packets[2].object()["latitude_e6"] as? Int == fix.point.latitudeE6)
        let old = try Message(type: 3, object: ["sid": UUID().uuidString])
        try await g.receive(32, old.encoded)
        #expect(await g.runtime.state.navigation.phase == .guiding)
        try await g.receive(32, Message(type: 3, object: ["sid": id.uuidString]).encoded)
        #expect(await g.runtime.state.navigation.id == nil)
        #expect(await g.runtime.state.navigation.instruction == nil)
        #expect(await requestedLocation(g, id: id, start: false))
        await g.runtime.handle(.location(id, .fix(fix)))
        #expect(try await g.messages(on: 32).isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func reconnectWaitsForTheSameGlassesRouteAndFreshReadinessBeforeSendingPosition() async throws {
        let g = try await capable()
        let id = try await begin(g)
        let body = try await guide(g, id)
        _ = try await g.messages(on: 32)
        let tiles = try NavigationTileTests().command(0x67, extra: ["sid": id.uuidString])
        let pending = try await requestTile(g, tiles)
        await g.runtime.handle(.closed(g.id, "Connection lost"))
        #expect(await g.runtime.state.navigation.phase == .reconnecting)
        let fix = WalkingFix(point: try samples.shape.path().points[1], time: .now, accuracy: 6)
        await g.runtime.handle(.location(id, .fix(fix)))
        let next = ConnectedGlasses(runtime: g.runtime, peer: g.peer)
        try await next.connect()
        #expect(try await next.messages(on: 32).map(\.type) == [0x30])
        try await acceptProfiles(next, id)
        try await next.receive(32, samples.ready(body).encoded)
        #expect(try await next.messages(on: 32).isEmpty)
        let status = try Message(type: 0x32, object: ["sid": id.uuidString, "state": "RECOVERING"])
        try await next.receive(32, status.encoded)
        let packet = try #require(try await next.messages(on: 32).first)
        #expect(packet.type == 0x23)
        var response = try packet.object()
        response["code"] = 0
        response["new_frame_required"] = true
        try await next.receive(32, Message(type: 0x24, object: response).encoded)
        let updates = try await next.messages(on: 32)
        #expect(updates.map(\.type) == [0x3c, 0x34, 0x3f, 0x33])
        #expect(try updates[1].object()["guidance_seq"] as? Int == 2)
        #expect(try updates[2].object()["latitude_e6"] as? Int == fix.point.latitudeE6)
        // The old request is still waiting for an ACK. Its number is free on the new connection.
        let fresh = try await requestTile(next, tiles)
        #expect(fresh.data == pending.data)
        await next.runtime.stopWalk()
        #expect(try await next.messages(on: 32).map(\.type) == [3])
    }

    @Test func lateRecoveryCannotResumeLocationBeforeADelayedTimeoutRuns() async throws {
        let g = try await capable()
        let id = try await begin(g)
        _ = try await guide(g, id)
        _ = try await g.messages(on: 32)
        await g.runtime.disconnectWalk()
        #expect(await g.runtime.state.navigation.phase == .reconnecting)
        await g.runtime.reconnectWalk(to: g.peer.id, at: .now.advanced(by: .seconds(61)))
        #expect(await g.runtime.state.navigation.phase == .idle)
        #expect(await g.runtime.state.navigation.issue != nil)
        #expect(await requestedLocation(g, id: id, start: false))
    }

    @Test func losingVerifiedMFiFallsBackToBLEWithoutRestartingTheWalk() async throws {
        let g = try await capable()
        let id = try await begin(g)
        _ = try await guide(g, id)
        _ = try await g.messages(on: 32)
        await g.runtime.handle(.accessory(g.id, .connected("com.rayneo.venus.pub")))
        #expect(await !g.runtime.state.mfiVerified)
        let packet = try CapabilityPacket.response("OK", ["small.navigation.main": "1.0.0.2"]).encoded()
        try await g.receive(6, packet, on: .mfi)
        #expect(await g.runtime.state.mfiVerified)
        let path = try samples.shape.path()
        let fix = WalkingFix(point: path.points[0], time: .now, accuracy: 5)
        await g.runtime.handle(.location(id, .fix(fix)))
        #expect(try await g.messages(on: 32, link: .mfi).map(\.type) == [0x34, 0x3f, 0x33])
        await g.runtime.handle(.accessory(g.id, .disconnected))
        let stale = try Message(type: 0x32, object: ["sid": id.uuidString, "reason": "GUIDANCE_STALE"])
        try await g.receive(32, stale.encoded)
        #expect(try await g.messages(on: 32).map(\.type) == [0x34, 0x3f, 0x33])
        #expect(await g.runtime.state.navigation.id == id)
        await g.runtime.stopWalk()
    }

    @Test func profileTimeoutEndsLocationAndLateReadinessCannotStartAWalk() async throws {
        let g = try await capable()
        let id = try await begin(g)
        let limit = ContinuousClock.now.advanced(by: .seconds(4))
        while await g.runtime.state.navigation.id != nil && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await g.runtime.state.navigation.phase == .idle)
        #expect(await g.runtime.state.navigation.issue != nil)
        #expect(await requestedLocation(g, id: id, start: false))
        try await acceptProfiles(g, id)
        #expect(try await g.messages(on: 32).isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func staleRequestsAndTileWorkBelongToTheOpenWalk() async throws {
        let g = try await capable()
        let id = try await begin(g)
        _ = try await guide(g, id)
        _ = try await g.messages(on: 32)
        let stale = try Message(type: 0x38, object: ["sid": id.uuidString, "reason": "GUIDANCE_STALE"])
        try await g.receive(32, stale.encoded)
        try await g.receive(32, stale.encoded)
        #expect(try await g.messages(on: 32).map(\.type) == [0x34])
        let tiles = try NavigationTileTests().command(0x67, extra: ["sid": id.uuidString])
        let packet = try await requestTile(g, tiles)
        #expect(packet.data.prefix(4) == Data("RVT1".utf8))
        #expect(try packet.object()["sid"] as? String == id.uuidString)
        #expect(try packet.object()["crc32"] as? UInt32 == NavigationFragments.crc32(packet.data))
        await g.runtime.stopWalk()
        try await g.receive(32, tiles.encoded)
        try await g.receive(32, stale.encoded)
        #expect(try await g.messages(on: 32).map(\.type) == [3])
    }

    @Test func outAndBackArrivalSendsFinalGuidanceAndEndsTheWalk() async throws {
        let g = try await capable()
        let a = try GeoPoint(latitude: 0, longitude: 0)
        let b = try GeoPoint(latitude: 0.0005, longitude: 0)
        let route = try WalkingRoute(name: "Return", points: [a, b, a])
        let id = try await begin(g, route: route)
        _ = try await guide(g, id)
        _ = try await g.messages(on: 32)
        let start = Date.now.addingTimeInterval(-4)
        for (index, point) in [a, b, a, a].enumerated() {
            let fix = WalkingFix(point: point, time: start.addingTimeInterval(Double(index)), accuracy: 4)
            await g.runtime.handle(.location(id, .fix(fix)))
        }
        #expect(await g.runtime.state.navigation.arrived == route.id)
        #expect(await g.runtime.state.navigation.phase == .idle)
        let messages = try await g.messages(on: 32)
        #expect(try messages.last { $0.type == 0x34 }?.object()["arrival"] as? Bool == true)
        #expect(messages.last?.type == 3)
        #expect(try messages.last?.object()["reason_code"] as? Int == 4)
    }

    @Test func locationLossAndArrivalEndTheWalkEvenInTheBackground() async throws {
        for arrived in [false, true] {
            let g = try await capable()
            let id = try await begin(g)
            _ = try await guide(g, id)
            _ = try await g.messages(on: 32)
            await g.runtime.setForeground(false)
            let route = try #require(await g.runtime.state.navigation.route)
            if arrived {
                for seconds in [-2.0, 0.0] {
                    let fix = WalkingFix(
                        point: route.points[2], time: Date.now.addingTimeInterval(seconds), accuracy: 4)
                    await g.runtime.handle(.location(id, .fix(fix)))
                }
                #expect(await g.runtime.state.navigation.arrived == route.id)
            } else {
                await g.runtime.handle(.location(id, .unavailable("Permission revoked")))
                #expect(await g.runtime.state.navigation.issue == "Permission revoked")
            }
            let output = try await g.messages(on: 32)
            #expect(output.last?.type == 3)
            #expect(try output.last?.object()["reason_code"] as? Int == (arrived ? 4 : 5))
            #expect(await g.runtime.state.navigation.id == nil)
        }
    }

    @Test func noLocationOrRouteLeavesThePhoneWhileAConflictAwaitsTheUser() async throws {
        let g = try await capable()
        let id = try await begin(g)
        let body = try await offer(g, id)
        try await g.receive(32, samples.ready(body).encoded)
        try await g.receive(32, Message(type: 2, object: ["sid": id.uuidString, "code": 9]).encoded)
        #expect(await g.runtime.state.navigation.phase == .confirming(9))
        #expect(try await g.messages(on: 32).isEmpty)
        await g.runtime.confirmWalk(false, id: id)
        let packets = try await g.messages(on: 32)
        #expect(packets.map(\.type) == [0x25])
        #expect(try packets.first?.object()["status"] as? String == "cancel")
        #expect(await g.runtime.state.navigation.phase == .idle)
    }
}

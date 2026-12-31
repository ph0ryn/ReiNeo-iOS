import Foundation
import Testing

@testable import ReiNeoKit

struct NavigationHandshakeTests {
    let shape = NavigationShapeTests()
    func make() throws -> NavigationHandshake {
        try NavigationHandshake(
            identity: RouteIdentity(sid: shape.sessionID, token: shape.token), destination: "Test Station",
            locale: "ja_JP", region: "JP")
    }

    func capabilities(_ handshake: NavigationHandshake, partial: Bool = false) throws -> Message {
        var body = try handshake.profile.query().object()
        for key in ["engine", "map", "route_scene"] {
            body["supported_\(key)_profiles"] = body.removeValue(forKey: "requested_\(key)_profiles")
        }
        if partial { body["supported_map_profiles"] = [] }
        body["supports_off_route_status"] = true
        return try Message(type: 0x31, object: body, sequence: 1, mode: 2)
    }

    func offered(_ handshake: inout NavigationHandshake) throws -> [String: Any] {
        let output = try handshake.receive(capabilities(handshake))
        let message = try #require(output.first)
        #expect(message.type == 1 && message.mode == 0 && message.sequence == 0)
        return try message.object()
    }

    func ready(_ start: [String: Any]) throws -> Message {
        var body = start
        body["runtime_version"] = "1"
        for name in ["mini_map_width", "mini_map_height", "overview_map_width", "overview_map_height"] {
            body[name] = 42
        }
        return try Message(type: 4, object: body)
    }

    @Test func startWaitsForAllProfilesAndBothRepliesInEitherOrder() throws {
        for readyFirst in [false, true] {
            var session = try make()
            let query = try session.profile.query()
            #expect(query.type == 0x30 && query.mode == 1 && query.sequence == 1)
            #expect(query.encoded.count == 258)
            #expect(try query.object()["request_id"] as? String == "capability-" + shape.sid)
            #expect(try session.receive(capabilities(session, partial: true)).isEmpty)
            #expect(session.phase == .checking)
            let body = try offered(&session)
            #expect(body["region"] as? String == "JP" && body["locale"] as? String == "ja-JP")
            #expect(body["driving_side"] as? Int == 2 && body["unit_system"] as? Int == 1)
            #expect(try body.nested("vector_map")?["content_version"] as? String == shape.sid)
            let accept = try Message(type: 2, object: body)
            let prepared = try ready(body)
            _ = try session.receive(readyFirst ? prepared : accept)
            #expect(session.phase != .guiding)
            _ = try session.receive(readyFirst ? accept : prepared)
            #expect(session.phase == .guiding && session.offRouteSupported)
            _ = try session.receive(prepared)
            #expect(session.phase == .guiding)
        }
    }

    @Test func differentProfilesOrDestinationsCannotMoveToGuidance() throws {
        var session = try make()
        var body = try offered(&session)
        var wrong = body
        wrong["sid"] = UUID().uuidString
        _ = try session.receive(ready(wrong))
        _ = try session.receive(Message(type: 2, object: wrong))
        #expect(session.phase == .starting)
        body["map_profile"] = "NONE"
        _ = try session.receive(Message(type: 2, object: body))
        #expect(session.phase == .idle)
        #expect(session.issue != nil)
    }

    @Test func conflictAppliesOnlyTheFirstChoiceAndDoesNotTreatAStartReceiptAsConsent() throws {
        var session = try make()
        let body = try offered(&session)
        let conflict = try Message(type: 2, object: ["sid": shape.sid, "code": 9])
        _ = try session.receive(conflict)
        _ = try session.receive(ready(body))
        _ = try session.receive(Message(type: 2, object: body))
        #expect(session.phase == .confirming(9))
        let decision = try Message(type: 0x25, object: ["sid": shape.sid, "confirm_type": 1, "status": "confirm"])
        #expect(try session.receive(decision) == [decision])
        #expect(session.phase == .guiding)
        #expect(try session.receive(decision).isEmpty)
        #expect(try session.confirm(false).isEmpty)

        var cancelled = try make()
        _ = try offered(&cancelled)
        _ = try cancelled.receive(conflict)
        let timedOut = try cancelled.expire()
        #expect(try timedOut.first?.object()["status"] as? String == "cancel")
        #expect(cancelled.phase == .idle)
    }

    @Test func reconnectionKeepsTheSameRouteWithoutReplayingStartAndMatchesEveryIdentifier() throws {
        var session = try make()
        let body = try offered(&session)
        _ = try session.receive(Message(type: 2, object: body))
        _ = try session.receive(ready(body))
        session.disconnected()
        #expect(session.phase == .reconnecting)
        let queries = try session.reconnected()
        #expect(queries.map(\.type) == [0x30])
        #expect(try session.receive(capabilities(session)).isEmpty)
        #expect(try session.receive(ready(body)).isEmpty)
        let status = try Message(type: 0x32, object: ["sid": shape.sid, "state": "RECOVERING"])
        let resume = try session.receive(status)
        #expect(resume.map(\.type) == [0x23])
        var result = try #require(resume.first).object()
        #expect(result["route_token"] as? String == shape.token)
        #expect(result["recovery_profile"] as? String == "CURRENT_TRUTH_V1")
        result["code"] = 0
        _ = try session.receive(Message(type: 0x24, object: result))
        #expect(session.phase == .recovering)
        result["new_frame_required"] = false
        let mismatches: [(String, Any)] = [
            ("sid", UUID().uuidString), ("route_token", UUID().uuidString),
            ("route_revision", 2), ("route_generation", 2), ("route_revision", true), ("route_generation", true),
        ]
        for (key, value) in mismatches {
            var wrong = result
            wrong[key] = value
            _ = try session.receive(Message(type: 0x24, object: wrong))
            #expect(session.phase == .recovering)
        }
        _ = try session.receive(Message(type: 0x24, object: result, sequence: 1, mode: 2))
        #expect(session.phase == .recovering)
        _ = try session.receive(Message(type: 0x24, object: result))
        #expect(session.phase == .guiding)
        let end = try Message(type: 3, object: ["sid": shape.sid, "reason_code": 1])
        #expect(try session.receive(end).isEmpty)
        #expect(session.phase == .idle)
    }
}

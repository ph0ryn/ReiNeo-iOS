import Foundation
import Testing

@testable import ReiNeoKit

struct NavigationShapeTests {
    let sessionID = UUID()
    var sid: String { sessionID.uuidString }
    let token = "87654321-1234-4234-8234-abcdef123456"

    func path() throws -> WalkingRoute {
        try WalkingRoute(
            name: "Test Station",
            points: [
                GeoPoint(latitude: 35, longitude: 139.002),
                GeoPoint(latitude: 35.001, longitude: 139.002),
                GeoPoint(latitude: 35.001, longitude: 139.001),
            ])
    }

    @Test func microdegreesUseBothAxesAndRouteHashesUseTheTravelMode() throws {
        let route = try path()
        let identity = try RouteIdentity(sid: sessionID, token: token)
        #expect(route.polyline == "_kfwaA_h_chGo}@??n}@")
        #expect(route.hashString == "3321afe2")
        let fragments = try route.fragments(identity: identity)
        let message = try #require(fragments.first)
        #expect(fragments.count == 1 && message.type == 0x3c)
        #expect(message.mode == 0 && message.sequence == 0)
        let frame = try message.object()
        #expect(frame["sid"] as? String == sid && frame["route_token"] as? String == token)
        #expect(frame["fragment_index"] as? Int == 0)
        #expect(frame["route_hash"] as? String == "3321afe2")
        #expect(frame["scene_id"] as? String == "route-1")
        #expect(frame["total_len"] as? Int == 509)
        #expect(frame["crc32"] as? UInt32 == NavigationFragments.crc32(message.data))
        let content = try #require(JSONSerialization.jsonObject(with: message.data) as? [String: Any])
        #expect(content["profile"] as? String == "ROUTE_SCENE_V1")
        #expect(content["overview_polyline6"] as? String == route.polyline)
        #expect(content["local_polyline6"] as? String == route.polyline)
        #expect(
            content["overview_bounds"] as? [String: Int] == [
                "south_e6": 35_000_000, "north_e6": 35_001_000, "west_e6": 139_001_000, "east_e6": 139_002_000,
            ])
        #expect(content["route_generation"] as? Int == 1)
    }

    @Test func fragmentsDoNotPadTheFinalPieceAndCarryTheWholeUnsignedCRC() throws {
        #expect(NavigationFragments.crc32(Data("123456789".utf8)) == 0xcbf4_3926)
        let bytes = Data(repeating: 22, count: 4097)
        let pieces = try NavigationFragments.split(bytes, type: 0x68, header: ["sid": sid]).fragments
        #expect(pieces.map { $0.data.count } == [4096, 1])
        #expect(try pieces[1].object()["fragment_offset"] as? Int == 4096)
        #expect(try pieces[1].object()["fragment_index"] as? Int == 1)
        #expect(try pieces[1].object()["crc32"] as? UInt32 == NavigationFragments.crc32(bytes))
        #expect(try NavigationFragments.split(Data(count: 131072), type: 0x3c, header: [:]).fragments.count == 32)
        #expect(throws: WireError.unsupported) {
            try NavigationFragments.split(Data([1]), type: 0x20, header: [:])
        }
        #expect(throws: WireError.tooLarge) {
            try NavigationFragments.split(Data(count: 65537), type: 0x68, header: [:])
        }
        #expect(throws: WireError.malformed) {
            try NavigationFragments.split(Data(count: 8), type: 0x68, header: [:])
        }
    }

    @Test func invalidCoordinatesRepeatedPointsAndUnsafeTokensAreRejected() throws {
        #expect(throws: (any Error).self) { try GeoPoint(latitude: -.infinity, longitude: .nan) }
        #expect(throws: (any Error).self) { try GeoPoint(latitude: -91, longitude: -3) }
        let point = try GeoPoint(latitude: -35.1029385, longitude: -139.123456)
        #expect(point.latitudeE6 == -35_102_939)
        #expect(throws: (any Error).self) { try WalkingRoute(name: "Unit", points: [point, point]) }
        #expect(throws: (any Error).self) {
            try WalkingRoute(name: String(repeating: "駅", count: 33), points: path().points)
        }
        #expect(throws: WireError.malformed) { try RouteIdentity(token: "") }
        #expect(throws: WireError.malformed) { try RouteIdentity(token: String(repeating: "x", count: 129)) }
    }
}

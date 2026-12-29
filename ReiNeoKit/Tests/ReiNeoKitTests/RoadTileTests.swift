import Foundation
import Testing

@testable import ReiNeoKit

struct RoadTileTests {
    let sample = NavigationShapeTests()

    @Test func walkingTrailIsClippedIntoOnlyTheRequestedTile() throws {
        let source = RouteTiles(route: try sample.path())
        let tile = try TileAddress(z: 16, x: 58072, y: 25958)
        let result = try source.encode(tile)
        let expected = RoadLine(kind: 4, points: [.init(2219, 2734), .init(2219, 1824), .init(1474, 1824)])
        #expect(try result == RoadTile.encode([expected]))
        let blank = try source.encode(TileAddress(z: 16, x: 58071, y: 25958))
        #expect(blank.count == 9)
        #expect(NavigationFragments.crc32(blank) == 3_643_557_848)
        #expect(throws: WireError.malformed) { try TileAddress(z: 16, x: 65536, y: 0) }
        #expect(throws: WireError.malformed) { try TileAddress(z: -1, x: 0, y: 0) }
        #expect(throws: WireError.malformed) { try TileAddress(z: 23, x: 0, y: 0) }
    }

    @Test func vectorTileExamplesKeepEndpointsDeltasAndFragmentBoundaries() throws {
        let points: [TilePoint] = [.init(2219, 2734), .init(2219, 1824), .init(1474, 1824)]
        let sample = try RoadTile.encode([RoadLine(kind: 1, points: points)])
        #expect(sample.count == 21)
        #expect(NavigationFragments.crc32(sample) == 1_489_321_158)
        let path = try RoadTile.encode([RoadLine(kind: 1, points: (128...2168).map { TilePoint($0, 0) })])
        #expect(path.count == 4096 && NavigationFragments.crc32(path) == 2_655_489_560)
        let longer = try RoadTile.encode([RoadLine(kind: 1, points: (0...2041).map { TilePoint($0, 0) })])
        #expect(longer.count == 4097 && NavigationFragments.crc32(longer) == 735_877_888)
        for bad in [
            RoadLine(kind: 7, points: points), RoadLine(kind: 1, points: [.init(0, 0)]),
            RoadLine(kind: 0, points: [.init(0, 0), .init(4097, 0)]),
        ] {
            #expect(throws: WireError.malformed) { try RoadTile.encode([bad]) }
        }
    }

    @Test func crossingATileWithNoPointInsideStillProducesTheVisibleSegment() throws {
        let route = try WalkingRoute(
            name: "Cross",
            points: [
                GeoPoint(latitude: 0, longitude: -1), GeoPoint(latitude: 0, longitude: 11),
            ])
        let tile = try TileAddress(z: 6, x: 32, y: 32)
        let data = try RouteTiles(route: route).encode(tile)
        #expect(try data == RoadTile.encode([RoadLine(kind: 4, points: [.init(0, 0), .init(4096, 0)])]))
    }

    @Test func crossingTheDateLineDoesNotDrawAcrossTheCenterOfTheMap() throws {
        let route = try WalkingRoute(
            name: "Cross",
            points: [
                GeoPoint(latitude: 0, longitude: 179), GeoPoint(latitude: 0, longitude: -179),
            ])
        let source = RouteTiles(route: route)
        #expect(try source.encode(TileAddress(z: 5, x: 16, y: 16)).count == 9)
        #expect(try source.encode(TileAddress(z: 5, x: 31, y: 16)).count > 9)
        #expect(try source.encode(TileAddress(z: 5, x: 0, y: 16)).count > 9)
    }
}

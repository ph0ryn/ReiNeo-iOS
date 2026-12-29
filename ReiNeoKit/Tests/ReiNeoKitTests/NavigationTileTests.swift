import Foundation
import Testing

@testable import ReiNeoKit

struct NavigationTileTests {
    let sid = "12345678-1234-4234-8234-123456789abc"
    let address = ["z": 16, "x": 58072, "y": 25958]
    let time = ContinuousClock.now

    func command(_ type: UInt32, id: Int = 1, generation: Int = 1, extra: [String: Any] = [:]) throws -> Message {
        var body: [String: Any] = ["sid": sid, "request_id": id, "viewport_generation": generation]
        if type == 0x67 { body["tiles"] = [address] }
        if type == 0x69 || type == 0x6a {
            for (name, value) in address { body[name] = value }
        }
        for (name, value) in extra { body[name] = value }
        return try Message(type: type, object: body)
    }

    @Test func missingFragmentsAreRetriedSelectivelyAndOnlyTwiceForTheSameGenerationAndChecksum() throws {
        var tiles = NavigationTiles(sid: sid)
        let request = try #require(try tiles.accept(command(0x67), now: time))
        let tile = try TileAddress(address)
        let data = Data(repeating: 45, count: 4097)
        let crc = NavigationFragments.crc32(data)
        let parts = try tiles.supply(data, tile: tile, for: request.key, now: time)
        #expect(parts.map(\.type) == [0x68, 0x68])
        #expect(try parts[1].object()["request_id"] as? Int == 1)
        #expect(try parts[1].object()["viewport_generation"] as? Int == 1)
        #expect(try parts[1].object()["crc32"] as? UInt32 == crc)
        let retry: [String: Any] = [
            "retryable": true, "retry_mode": "MISSING_FRAGMENTS", "missing_fragments": 2, "crc32": crc,
        ]
        #expect(try tiles.acknowledge(command(0x6a, generation: 2, extra: retry), now: time).isEmpty)
        #expect(try tiles.acknowledge(command(0x69, extra: ["crc32": 0]), now: time).isEmpty)
        #expect(try tiles.acknowledge(command(0x6a, extra: retry), now: time) == [parts[1]])
        #expect(
            try tiles.acknowledge(
                command(0x6a, extra: ["crc32": crc, "retryable": true, "retry_mode": "FULL_TILE"]), now: time)
                == parts)
        let failure = try tiles.acknowledge(command(0x6a, extra: retry), now: time)
        #expect(failure.first?.type == 0x6c)
        #expect(try failure.first?.object()["retryable"] as? Bool == false)
        #expect(tiles.nextCheck == nil)
        #expect(try tiles.accept(command(0x67), now: time) == nil)
        #expect(try tiles.accept(command(0x67, generation: 2), now: time) != nil)
    }

    @Test func oneProbeChecksUnresolvedTilesAndAnAckDoesNotResendAnything() throws {
        var tiles = NavigationTiles(sid: sid)
        let request = try #require(try tiles.accept(command(0x67), now: time))
        let data = try RoadTile.encode([])
        _ = try tiles.supply(data, tile: TileAddress(address), for: request.key, now: time)
        #expect(try tiles.check(now: time.advanced(by: .milliseconds(1499))).isEmpty)
        let check = try tiles.check(now: time.advanced(by: .milliseconds(1500)))
        #expect(check.map(\.type) == [0x6d])
        #expect(try check[0].object()["crc32"] as? UInt32 == 3_643_557_848)
        #expect(try tiles.check(now: time.advanced(by: .seconds(3))).isEmpty)
        #expect(
            try tiles.acknowledge(
                command(0x69, extra: ["crc32": 3_643_557_848]), now: time.advanced(by: .seconds(4))
            ).isEmpty)
        #expect(tiles.nextCheck == nil)
    }

    @Test func cancellationsDeadlinesAndLateCompletionsNeverResurrectATile() throws {
        var tiles = NavigationTiles(sid: sid)
        try tiles.cancel(command(0x6b), now: time)
        #expect(try tiles.accept(command(0x67), now: time) == nil)
        let short = try #require(try tiles.accept(command(0x67, id: 2, extra: ["deadline_ms": 500]), now: time))
        let late = try tiles.supply(
            nil, tile: TileAddress(address), for: short.key, now: time.advanced(by: .milliseconds(500)))
        #expect(late.isEmpty)
        let active = try #require(try tiles.accept(command(0x67, id: 3), now: time))
        try tiles.cancel(command(0x6b, id: 3), now: time)
        #expect(try tiles.supply(nil, tile: TileAddress(address), for: active.key, now: time).isEmpty)
        #expect(tiles.nextCheck == nil)
        let failed = try #require(try tiles.accept(command(0x67, id: 4), now: time))
        let reply = try tiles.supply(nil, tile: TileAddress(address), for: failed.key, now: time)
        #expect(try reply.first?.object()["code"] as? Int == 52)
        #expect(try reply.first?.object()["retryable"] as? Bool == true)
    }

    @Test func malformedOrOversizedRequestsAreRejectedBeforeWorkStarts() throws {
        for invalid: [String: Any] in [
            ["tiles": [address, address]], ["tiles": []], ["request_id": 0],
            ["tiles": [["z": 17, "x": 0, "y": 0]]], ["view_mode": "unknown"], ["deadline_ms": 0],
        ] {
            var tiles = NavigationTiles(sid: sid)
            #expect(throws: WireError.malformed) { try tiles.accept(command(0x67, extra: invalid), now: time) }
        }
    }
}

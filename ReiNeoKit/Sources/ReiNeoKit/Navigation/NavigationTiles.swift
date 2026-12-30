import Foundation

/// One request can cover several tiles. A frame ACK cannot finish a tile, and a tile ACK cannot finish its siblings.
struct NavigationTiles {
    typealias Instant = ContinuousClock.Instant

    struct Key: Hashable, Sendable {
        let request: Int
        let viewport: Int

        init(_ body: [String: Any]) throws {
            guard let id = body["request_id"] as? Int, id > 0,
                let generation = body["viewport_generation"] as? Int, generation > 0
            else { throw WireError.malformed }
            request = id
            viewport = generation
        }
    }

    struct Work: Sendable, Equatable {
        let key: Key
        let tiles: [TileAddress]
        let deadline: Instant
    }

    private struct Sent {
        let crc: UInt32
        let fragments: [Message]
        var checkAt: Instant?
        var retries = 0
    }

    private struct Request {
        let deadline: Instant
        var loading: Set<TileAddress>
        var pending: [TileAddress: Sent] = [:]
    }

    private let sid: String
    private var requests: [Key: Request] = [:]
    private var finished: [(key: Key, time: Instant)] = []

    init(sid: String) { self.sid = sid }

    var nextCheck: Instant? {
        requests.values.map { request in
            min(request.deadline, request.pending.values.compactMap(\.checkAt).min() ?? request.deadline)
        }.min()
    }

    private func header(_ key: Key, _ tile: TileAddress) -> [String: Any] {
        [
            "sid": sid, "request_id": key.request, "viewport_generation": key.viewport,
            "x": tile.x, "y": tile.y, "z": tile.z,
        ]
    }

    private func fields(_ message: Message) throws -> [String: Any] {
        guard message.version == 1, message.mode <= 2, message.mode != 0 || message.sequence == 0,
            message.data.isEmpty
        else { throw WireError.malformed }
        let body = try message.object()
        guard body["sid"] as? String == sid else { throw WireError.malformed }
        return body
    }

    private mutating func retire(_ key: Key, now: Instant) {
        requests[key] = nil
        if finished.contains(where: { $0.key == key }) { return }
        if finished.count >= 128 { finished.removeFirst() }
        finished.append((key, now))
    }

    private mutating func expire(_ now: Instant) {
        for (key, request) in requests where now >= request.deadline { retire(key, now: now) }
        finished.removeAll { now - $0.time >= .seconds(120) }
    }

    private mutating func update(_ request: Request, for key: Key, now: Instant) {
        if request.loading.isEmpty && request.pending.isEmpty {
            retire(key, now: now)
        } else {
            requests[key] = request
        }
    }

    mutating func accept(_ message: Message, now: Instant = .now) throws -> Work? {
        let body = try fields(message)
        let key = try Key(body)
        guard message.type == 0x67, let items = body["tiles"] as? [[String: Any]], (1...16).contains(items.count),
            body["view_mode"] == nil || ["MINI", "OVERVIEW"].contains(body["view_mode"] as? String ?? ""),
            body["deadline_ms"] == nil || (body["deadline_ms"] as? Int ?? 0) > 0
        else { throw WireError.malformed }
        let tiles = try items.map(TileAddress.init)
        guard Set(tiles).count == tiles.count else { throw WireError.malformed }
        expire(now)
        guard requests[key] == nil, !finished.contains(where: { $0.key == key }) else { return nil }
        guard requests.count < 8 else { throw WireError.tooLarge }
        let millis = min(body["deadline_ms"] as? Int ?? 15000, 15000)
        let deadline = now.advanced(by: .milliseconds(millis))
        requests[key] = Request(deadline: deadline, loading: Set(tiles))
        return Work(key: key, tiles: tiles, deadline: deadline)
    }

    @discardableResult
    mutating func cancel(_ packet: Message, now: Instant = .now) throws -> Key {
        let key = try Key(fields(packet))
        expire(now)
        retire(key, now: now)
        return key
    }

    private func failed(_ key: Key, tile: TileAddress, retryable: Bool) throws -> Message {
        var body = header(key, tile)
        body["code"] = 52
        body["retryable"] = retryable
        return try Message(type: 0x6c, object: body)
    }

    mutating func supply(_ bytes: Data?, tile: TileAddress, for key: Key, now: Instant = .now) throws -> [Message] {
        expire(now)
        guard var request = requests[key], request.loading.remove(tile) != nil else { return [] }
        defer { update(request, for: key, now: now) }
        guard let bytes else { return [try failed(key, tile: tile, retryable: true)] }
        let fragments = try NavigationFragments.split(bytes, type: 0x68, header: header(key, tile))
        let probe = now.advanced(by: .milliseconds(1500))
        request.pending[tile] = Sent(
            crc: NavigationFragments.crc32(bytes), fragments: fragments,
            checkAt: probe < request.deadline ? probe : nil)
        return fragments
    }

    mutating func acknowledge(_ packet: Message, now: Instant = .now) throws -> [Message] {
        let body = try fields(packet)
        let key = try Key(body)
        let tile = try TileAddress(body)
        expire(now)
        guard var request = requests[key], var sent = request.pending[tile],
            let crc = body["crc32"] as? UInt32, crc == sent.crc
        else { return [] }
        defer { update(request, for: key, now: now) }
        request.pending[tile] = nil
        guard packet.type == 0x6a, body.flag("retryable") == true else { return [] }
        let parts: [Message]
        switch body["retry_mode"] as? String {
        case "FULL_TILE": parts = sent.fragments
        case "MISSING_FRAGMENTS":
            guard let mask = body["missing_fragments"] as? Int, mask > 0 else { return [] }
            parts = sent.fragments.enumerated().compactMap { (mask & (1 << $0.offset)) != 0 ? $0.element : nil }
        default: return []
        }
        guard !parts.isEmpty else { return [] }
        guard sent.retries < 2 else { return [try failed(key, tile: tile, retryable: false)] }
        sent.retries += 1
        request.pending[tile] = sent
        return parts
    }

    mutating func check(now: Instant = .now) throws -> [Message] {
        expire(now)
        var result: [Message] = []
        for (key, request) in requests {
            for (tile, sent) in request.pending {
                guard let due = sent.checkAt, now >= due else { continue }
                var body = header(key, tile)
                body["crc32"] = sent.crc
                result.append(try Message(type: 0x6d, object: body))
                requests[key]?.pending[tile]?.checkAt = nil
            }
        }
        return result
    }
}

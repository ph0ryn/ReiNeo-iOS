import Foundation

/// The walk can reconnect, but in-flight requests and acknowledgements belong to one connection.
final class TileSession {
    let connection: UUID
    private let walk: UUID
    private let source: RouteTiles
    private weak var runtime: GlassesRuntime?
    private var tiles: NavigationTiles
    private var loads: [NavigationTiles.Key: Task<Void, Never>] = [:]
    private let deadline = SessionDeadline()

    init(walk: UUID, connection: UUID, source: RouteTiles, runtime: GlassesRuntime) {
        self.walk = walk
        self.connection = connection
        self.source = source
        self.runtime = runtime
        tiles = NavigationTiles(sid: walk.uuidString)
    }

    deinit {
        for load in loads.values { load.cancel() }
    }

    func receive(_ message: Message) throws -> [Message] {
        defer { scheduleCheck() }
        switch message.type {
        case 0x67:
            guard let work = try tiles.accept(message) else { return [] }
            loads[work.key] = Task.detached(priority: .utility) { [weak runtime, walk, connection, source] in
                for address in work.tiles {
                    guard !Task.isCancelled, ContinuousClock.now < work.deadline else { break }
                    let encoded: Data?
                    do { encoded = try source.encode(address) } catch { encoded = nil }
                    await runtime?.supplyTile(encoded, address, for: work.key, id: walk, connection: connection)
                }
                await runtime?.completedTiles(work.key, id: walk, connection: connection)
            }
        case 0x69, 0x6a:
            return try tiles.acknowledge(message)
        case 0x6b:
            let key = try tiles.cancel(message)
            loads.removeValue(forKey: key)?.cancel()
        default: break
        }
        return []
    }

    func supply(_ bytes: Data?, _ tile: TileAddress, for key: NavigationTiles.Key) throws -> [Message] {
        defer { scheduleCheck() }
        return try tiles.supply(bytes, tile: tile, for: key)
    }

    func completed(_ key: NavigationTiles.Key) {
        loads[key] = nil
    }

    func check() throws -> [Message] {
        defer { scheduleCheck() }
        return try tiles.check()
    }

    private func scheduleCheck() {
        guard let next = tiles.nextCheck else { return deadline.cancel() }
        guard deadline.end != next else { return }
        deadline.arm(at: next) { [weak runtime, walk, connection] in
            await runtime?.inspectTiles(walk, connection: connection)
        }
    }
}

extension GlassesRuntime {
    private func currentTiles(_ id: UUID, connection: UUID) -> TileSession? {
        guard !Task.isCancelled, let walk, walk.id == id, device?.id == connection,
            walk.handshake.phase == .guiding, let tiles = walk.tiles, tiles.connection == connection
        else { return nil }
        return tiles
    }

    fileprivate func supplyTile(
        _ bytes: Data?, _ tile: TileAddress, for key: NavigationTiles.Key, id: UUID, connection: UUID
    ) {
        guard let tiles = currentTiles(id, connection: connection) else { return }
        do { try sendNavigation(tiles.supply(bytes, tile, for: key)) } catch {
            log("Couldn’t send a navigation tile")
        }
    }

    fileprivate func completedTiles(_ key: NavigationTiles.Key, id: UUID, connection: UUID) {
        currentTiles(id, connection: connection)?.completed(key)
    }

    fileprivate func inspectTiles(_ id: UUID, connection: UUID) {
        guard let tiles = currentTiles(id, connection: connection) else { return }
        do { try sendNavigation(tiles.check()) } catch { log("Couldn’t check a navigation tile") }
    }
}

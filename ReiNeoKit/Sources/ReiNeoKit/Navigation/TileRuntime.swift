import Foundation

extension GlassesRuntime {
    func handleTile(_ message: Message, walk: WalkSession) throws {
        guard let connection = device?.id else { return }
        switch message.type {
        case 0x67:
            guard let work = try walk.tiles.accept(message) else { return }
            let source = walk.source
            walk.loads[work.key] = Task.detached(priority: .utility) { [weak self, id = walk.id] in
                for address in work.tiles {
                    guard !Task.isCancelled, ContinuousClock.now < work.deadline else { break }
                    let encoded: Data?
                    do { encoded = try source.encode(address) } catch { encoded = nil }
                    await self?.supplyTile(encoded, address, work: work, id: id, connection: connection)
                }
                await self?.completedTiles(work.key, id: id, connection: connection)
            }
        case 0x69, 0x6a:
            try sendNavigation(walk.tiles.acknowledge(message))
        case 0x6b:
            try walk.tiles.cancel(message)
            let key = try NavigationTiles.Key(message.object())
            walk.loads.removeValue(forKey: key)?.cancel()
        default: return
        }
        scheduleTileCheck(walk, connection: connection)
    }

    private func supplyTile(
        _ bytes: Data?, _ tile: TileAddress, work: NavigationTiles.Work, id: UUID, connection: UUID
    ) {
        guard !Task.isCancelled, let walk, walk.id == id, device?.id == connection,
            walk.handshake.phase == .guiding
        else { return }
        do { try sendNavigation(walk.tiles.supply(bytes, tile: tile, for: work.key)) } catch {
            log("Couldn’t send a navigation tile")
        }
        scheduleTileCheck(walk, connection: connection)
    }

    private func completedTiles(_ key: NavigationTiles.Key, id: UUID, connection: UUID) {
        guard !Task.isCancelled, let walk, walk.id == id, device?.id == connection else { return }
        walk.loads[key] = nil
    }

    private func scheduleTileCheck(_ walk: WalkSession, connection: UUID) {
        walk.tileCheck?.cancel()
        guard let deadline = walk.tiles.nextCheck else { return }
        walk.tileCheck = Task { [weak self, id = walk.id] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.inspectTiles(id, connection: connection)
        }
    }

    private func inspectTiles(_ id: UUID, connection: UUID) {
        guard !Task.isCancelled, let walk, walk.id == id, device?.id == connection,
            walk.handshake.phase == .guiding
        else { return }
        do { try sendNavigation(walk.tiles.check()) } catch { log("Couldn’t check a navigation tile") }
        scheduleTileCheck(walk, connection: connection)
    }
}

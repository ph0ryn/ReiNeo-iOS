import Foundation

public enum AccessoryState: Equatable, Sendable {
    case disconnected, opening(String), connected(String), unavailable(String)
}

enum LinkEvent: Sendable {
    case unavailable(String), available, found(Peer), scanEnded
    case opened(UUID, Peer), failed(Peer, String), closed(UUID, String)
    case input(UUID, DeviceSession.Input), problem(UUID, String)
    case accessory(UUID, AccessoryState), ancs(UUID, Bool)
    case written(UUID, Link, Data)
    case diagnostic(String)
}

enum LinkCommand: Sendable {
    case connect(Peer), scan, stopScan, cancel(UUID)
    case read(UUID), bond(UUID), subscribe(UUID)
    case write(UUID, Link, Data)
    case monitorAccessory(UUID, Peer, String?)
    case pickAccessory
}

/// The first frame remains in the queue until the OS has accepted its final byte.
struct WriteQueue {
    private var frames: [Data] = []
    private var count = 0

    mutating func append(_ bytes: Data) throws {
        guard !bytes.isEmpty else { throw WireError.malformed }
        guard bytes.count <= 1_048_576 - count else { throw WireError.tooLarge }
        frames.append(bytes)
        count += bytes.count
    }

    func prefix(_ maximum: Int) -> Data? {
        guard maximum > 0 else { return nil }
        return frames.first?.prefix(maximum)
    }

    mutating func consume(_ length: Int) {
        frames[0].removeFirst(length)
        count -= length
        if frames[0].isEmpty { frames.removeFirst() }
    }
}

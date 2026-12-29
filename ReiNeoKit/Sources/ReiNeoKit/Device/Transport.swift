import Foundation

public enum AccessoryState: Equatable, Sendable {
    case disconnected
    case authenticating
    case opening(String)
    case connected(String)
    case unavailable(String)

    public var canPair: Bool {
        switch self {
        case .disconnected, .unavailable: true
        case .authenticating, .opening, .connected: false
        }
    }
}

enum LinkEvent: Sendable {
    case connectionOpportunity(UUID)
    case waiting(UUID)
    case unavailable(String)
    case available
    case found(Peer)
    case scanEnded
    case opened(UUID, Peer)
    case failed(Peer, String)
    case closed(UUID, String)
    case input(UUID, DeviceSession.Input)
    case problem(UUID, String)
    case accessory(UUID, AccessoryState)
    case ancs(UUID, Bool)
    case written(UUID, Link, Data)
    case location(UUID, WalkLocationEvent)
    case diagnostic(String)
}

enum LinkCommand: Sendable {
    case connect(Peer)
    case scan, stopScan
    case cancel(UUID)
    case cancelSelection(UUID)
    case read(UUID)
    case bond(UUID)
    case subscribe(UUID)
    case write(UUID, Link, Data)
    case monitorAccessory(UUID, Peer, String?)
    case pickAccessory
    case startLocation(UUID), stopLocation(UUID)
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

import Foundation

public enum AccessoryState: Equatable, Sendable {
    case disconnected
    case notFound
    case authenticating
    case opening(String)
    case connected(String)
    case unavailable(String)

    public var canPair: Bool {
        switch self {
        case .disconnected, .notFound, .unavailable: true
        case .authenticating, .opening, .connected: false
        }
    }
}

enum BluetoothUnavailable: Equatable, Sendable {
    case poweredOff, unauthorized, unsupported, resetting, other(String)

    var message: String {
        switch self {
        case .poweredOff: "Turn on Bluetooth in Settings to connect your glasses."
        case .unauthorized: "Allow Bluetooth access for ReiNeo in Settings."
        case .unsupported: "Bluetooth isn’t supported on this device."
        case .resetting: "Bluetooth is restarting."
        case .other(let message): message
        }
    }
}

enum RemoteWriteOutcome: String, Sendable, Equatable {
    case queued, noGlasses, linkUnavailable, busy, stale
}

enum LinkEvent: Sendable {
    case connectionOpportunity(UUID)
    case waiting(UUID)
    case unavailable(BluetoothUnavailable)
    case available
    case found(Peer)
    case scanEnded
    case opened(UUID, Peer)
    case failed(Peer, String)
    case closed(UUID, String)
    case input(UUID, DeviceSession.Input, receivedAt: ContinuousClock.Instant = .now)
    case problem(UUID, String)
    case accessory(UUID, AccessoryState)
    case accessoryPickerFailed(UUID, String)
    case ancs(UUID, Bool)
    case ancsRequestFailed(UUID, String)
    case written(UUID, Link, Data, receipt: UInt16? = nil)
    case location(UUID, WalkLocationEvent)
    case weatherLocation(UUID, WeatherLocationEvent)
    case network(Bool)
    case completionExpired(SpeechCompletion)
    case clockChanged
    case diagnostic(String)
}

enum LinkCommand: Sendable {
    case connect(Peer, reconnect: Bool)
    case scan, stopScan
    case cancel(UUID)
    case cancelSelection(UUID)
    case read(UUID)
    case readANCS(UUID)
    case requestANCS(UUID)
    case bond(UUID)
    case subscribe(UUID)
    case write(UUID, Link, Data, receipt: UInt16? = nil)
    case remoteWrite(PendingRemoteWrite, UUID, Data)
    case monitorAccessory(UUID, Peer, String?)
    case accessoryVerified(UUID, ContinuousClock.Instant)
    case pickAccessory(UUID)
    case startLocation(UUID), stopLocation(UUID)
    case weatherLocation(UUID, WeatherLocation?, deadline: ContinuousClock.Instant), stopWeatherLocation(UUID)
    case beginCompletion(SpeechCompletion), endCompletion(SpeechCompletion)
}

/// The first frame remains in the queue until the OS has accepted its final byte.
struct WriteQueue {
    private var frames: [(bytes: Data, receipt: UInt16?)] = []
    private var count = 0
    var isEmpty: Bool { frames.isEmpty }

    mutating func append(_ bytes: Data, receipt: UInt16? = nil) throws {
        guard !bytes.isEmpty else { throw WireError.malformed }
        guard bytes.count <= 1_048_576 - count else { throw WireError.tooLarge }
        frames.append((bytes, receipt))
        count += bytes.count
    }

    func prefix(_ maximum: Int) -> Data? {
        guard maximum > 0 else { return nil }
        return frames.first?.bytes.prefix(maximum)
    }

    @discardableResult
    mutating func consume(_ length: Int) -> UInt16? {
        frames[0].bytes.removeFirst(length)
        count -= length
        return frames[0].bytes.isEmpty ? frames.removeFirst().receipt : nil
    }
}

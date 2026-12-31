import Foundation

public struct Peer: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
}

public enum Link: String, Codable, Sendable, CaseIterable {
    case ble = "BLE"
    case mfi = "MFi"
}

/// Transport acknowledgments never imply that a setting or a feature change succeeded.
public struct DeliveryReport: Sendable, Equatable {
    public internal(set) var pending = 0
    public internal(set) var confirmed = 0
    public internal(set) var unconfirmed = 0
    public internal(set) var lastMilliseconds: Int?
}

/// All mutable state is confined to GlassesRuntime. A reconnect always creates a new session.
final class DeviceSession {
    struct PendingInputOverflow: Error {}

    enum Input: Sendable {
        case status(Data)
        case bonded, subscribed
        case bytes(Link, Data)
    }

    enum Action: Equatable {
        case diagnostic(String)
        case saveClient(Data)
        case save(Registration)
        case subscribe, bond, readStatus, retryReadStatus, needsAuthorization, ready
        case write(Link, Data)
        case deliver(Link, Frame)
        case rewindOverflow(Link, Frame)
        case alsoReceivedOnBLE(Frame)
        case invalid(Link, WireError)
        case acknowledged(Link, UInt16, UInt8)
    }

    private enum Step {
        case checking, subscribing, authenticating, bonding, verifying, authorizing, ready
    }

    let id: UUID
    let peer: Peer
    private let selected: Bool
    private let requiresAuthorization: Bool
    private let identity: AppIdentity?
    private let pairingClient: Data?
    private(set) var registration: Registration?
    private var handshake: Handshake?
    private var step = Step.checking
    private var isFirstPairing = false
    private var verificationRetries = 0
    private var decoders: [Link: FrameDecoder] = [:]
    private var next: UInt16 = 0
    var lastNumber: UInt16 { next }
    private typealias EarlyFrame = (link: Link, frame: Frame, received: ContinuousClock.Instant)
    private static let pendingLifetime: Duration = .seconds(5)
    private static let pendingLimit = 128
    private var waiting: [EarlyFrame] = []
    private var earlyRewind = (count: 0, bytes: 0)
    private var rejectedRewind: EarlyFrame?
    private var recent: [(link: Link, frame: Frame)] = []
    private struct Request {
        let link: Link
        let bus: UInt8
        let sent: ContinuousClock.Instant
        var deadline: ContinuousClock.Instant { sent.advanced(by: .seconds(5)) }
    }
    private var requests: [UInt16: Request] = [:]
    private(set) var delivery = DeliveryReport()
    func awaitsAcknowledgment(_ number: UInt16) -> Bool { requests[number] != nil }
    var nextDeadline: ContinuousClock.Instant? { requests.values.map(\.deadline).min() }

    init(
        id: UUID = UUID(), peer: Peer, saved: Registration?, selected: Bool, identity: AppIdentity? = nil,
        requiresAuthorization: Bool = false, pairingClient: Data? = nil
    ) {
        self.id = id
        self.peer = peer
        self.selected = selected
        self.requiresAuthorization = requiresAuthorization
        self.registration = saved
        self.identity = identity
        self.pairingClient = pairingClient
    }

    var stepDescription: String {
        switch step {
        case .checking: "checking pairing status"
        case .bonding: "waiting for Bluetooth pairing"
        case .subscribing: "subscribing to BLE notifications"
        case .authenticating: "authenticating with glasses"
        case .verifying: "verifying registration"
        case .authorizing: "waiting for iOS approval"
        case .ready: "connected"
        }
    }

    var isReady: Bool { step == .ready }
    var needsAuthorization: Bool { step == .authorizing }
    var serial: String? { handshake?.serial }

    func finishAuthorization(now: ContinuousClock.Instant = .now) throws -> [Action] {
        guard needsAuthorization, let registration else { throw PairingError.unexpectedState }
        return confirm(registration, now: now)
    }

    private func confirm(_ record: Registration, now: ContinuousClock.Instant) -> [Action] {
        guard !record.confirmed else { return activate(now: now) }
        var record = record
        record.confirmed = true
        registration = record
        return [.save(record)] + activate(now: now)
    }

    private func activate(now: ContinuousClock.Instant) -> [Action] {
        step = .ready
        var actions: [Action] = [.ready]
        for item in waiting where now - item.received < Self.pendingLifetime {
            actions.append(.deliver(item.link, item.frame))
        }
        if let rejectedRewind, now - rejectedRewind.received < Self.pendingLifetime {
            actions.append(.rewindOverflow(rejectedRewind.link, rejectedRewind.frame))
        }
        waiting.removeAll()
        earlyRewind = (0, 0)
        rejectedRewind = nil
        return actions
    }

    func reset(_ link: Link) {
        decoders[link] = nil
        for item in waiting where item.link == link {
            recent.removeAll { $0.frame == item.frame }
            if item.frame.bus == 29 {
                earlyRewind.count -= 1
                earlyRewind.bytes -= item.frame.payload.count
            }
        }
        if rejectedRewind?.link == link { rejectedRewind = nil }
        waiting.removeAll { $0.link == link }
        dropRequests { $0.link == link }
    }

    @discardableResult
    private func dropRequests(where matches: (Request) -> Bool) -> Int {
        let before = requests.count
        requests = requests.filter { !matches($0.value) }
        delivery.pending = requests.count
        delivery.unconfirmed += before - requests.count
        return before - requests.count
    }

    func expireRequests(at now: ContinuousClock.Instant) -> Int {
        dropRequests { $0.deadline <= now }
    }

    func accept(_ input: Input, now: ContinuousClock.Instant = .now) throws -> [Action] {
        switch (step, input) {
        case (.checking, .status(let bytes)):
            let status = try PairingStatus(bytes)
            if let registration, registration.id != peer.id { throw PairingError.differentGlasses }
            let action = try status.action(for: registration, selected: selected, pairingClient: pairingClient)
            isFirstPairing = action == .bond
            var actions: [Action] = []
            if isFirstPairing || registration == nil {
                let existing = registration?.client ?? pairingClient
                let client = try existing ?? Handshake.random(count: 6)
                if existing == nil { actions.append(.saveClient(client)) }
                registration = Registration(
                    id: peer.id, name: peer.name, address: status.address,
                    client: client, confirmed: false)
            }
            step = .subscribing
            return actions + [.subscribe]

        case (.subscribing, .subscribed):
            guard let registration else { throw PairingError.selectionRequired }
            let exchange = Handshake(registration, identity: identity)
            handshake = exchange
            step = .authenticating
            return try pairingRequest(exchange.hello(reconnecting: !isFirstPairing))

        case (.bonding, .bonded):
            step = .verifying
            return [.readStatus]

        case (.verifying, .status(let bytes)):
            let status = try PairingStatus(bytes)
            guard let record = registration else { throw PairingError.authenticationFailed }
            // The pairing write can complete before the glasses publish the new owner.
            if try status.action(for: record, selected: isFirstPairing) == .bond {
                guard verificationRetries < 20 else { throw PairingError.authenticationFailed }
                verificationRetries += 1
                return [.retryReadStatus]
            }
            if requiresAuthorization {
                step = .authorizing
                return [.needsAuthorization]
            }
            return confirm(record, now: now)

        case (_, .bytes(let link, let data)):
            var result: [Action] = []
            for decoded in decoders[link, default: FrameDecoder()].append(data, now: now) {
                switch decoded {
                case .success(let frame): result += try receive(frame, on: link, now: now)
                case .failure(let error): result.append(.invalid(link, error))
                }
            }
            return result
        default: throw PairingError.unexpectedState
        }
    }

    // Pairing uses its own TLV replies and handshake deadline. The glasses don't
    // send separate transport acknowledgments for these requests.
    private func pairingRequest(_ field: TLV) throws -> [Action] {
        let write = try packet(bus: 16, payload: field.encoded, needsAck: false)
        return [write, .diagnostic("Handshake sent 0x\(String(field.tag, radix: 16))")]
    }

    func packet(
        bus: UInt8, payload: Data, on link: Link = .ble, needsAck: Bool = true,
        now: ContinuousClock.Instant = .now
    ) throws -> Action {
        // Leave the high half of the number space for frames generated by the Mac console.
        guard requests.count < 32767 else { throw WireError.tooLarge }
        repeat { next = next == 32767 ? 1 : next + 1 } while requests[next] != nil
        let frame = Frame(number: next, bus: bus, payload: payload, needsAck: needsAck)
        let bytes = try frame.encode()
        if needsAck {
            requests[next] = Request(link: link, bus: bus, sent: now)
            delivery.pending = requests.count
        }
        return .write(link, bytes)
    }

    private func receive(_ frame: Frame, on link: Link, now: ContinuousClock.Instant) throws -> [Action] {
        if frame.isAck {
            guard !frame.needsAck, frame.payload.isEmpty,
                let request = requests[frame.number], request.bus == frame.bus
            else { return [] }
            requests[frame.number] = nil
            delivery.pending = requests.count
            guard now < request.deadline else {
                delivery.unconfirmed += 1
                return []
            }
            delivery.confirmed += 1
            let duration = (now - request.sent).components
            delivery.lastMilliseconds = Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000)
            return [.acknowledged(link, frame.number, frame.bus)]
        }
        var actions: [Action] = []
        if let ack = frame.acknowledgment {
            actions.append(.write(link, try ack.encode()))
            if let duplicate = recent.firstIndex(where: { $0.frame == frame }) {
                if link == .ble, recent[duplicate].link == .mfi {
                    recent[duplicate].link = .ble
                    if let index = waiting.firstIndex(where: { $0.frame == frame }) {
                        waiting[index].link = .ble
                    } else if isReady {
                        actions.append(.alsoReceivedOnBLE(frame))
                    }
                }
                return actions
            }
            recent.append((link, frame))
            if recent.count > 32 { recent.removeFirst() }
        }
        if frame.bus == 16 && link == .ble && step == .authenticating {
            for field in try TLV.parse(frame.payload) {
                let tag = "0x\(String(field.tag, radix: 16))"
                guard [0x11, 0x19, 0x21].contains(field.tag) else {
                    actions.append(.diagnostic("Ignored bus 16 tag \(tag)"))
                    continue
                }
                actions.append(.diagnostic("Handshake received \(tag)"))
                if let reply = try handshake?.receive(field) {
                    actions += try pairingRequest(reply)
                }
                if handshake?.authenticated == true {
                    // RNLink must start pairing before iOS completes the BLE bond for ANCS.
                    step = isFirstPairing ? .bonding : .verifying
                    actions.append(isFirstPairing ? .bond : .readStatus)
                }
            }
        } else if isReady {
            actions.append(.deliver(link, frame))
        } else if frame.bus != 16 {
            try bufferUntilVerified((link, frame, now))
        }
        return actions
    }

    private func bufferUntilVerified(_ item: EarlyFrame) throws {
        // A restored subscription can deliver an entire clip before the first settings report.
        // Keep its budget separate while preserving arrival order across all buses.
        if item.frame.bus == 29 {
            guard rejectedRewind == nil else { return }
            let size = item.frame.payload.count
            guard earlyRewind.count < RewindWindow.packetLimit,
                size <= RewindWindow.byteLimit - earlyRewind.bytes
            else {
                // Keep one envelope for the error reply. Never play a partial clip into a new session.
                rejectedRewind = item
                waiting.removeAll { $0.frame.bus == 29 }
                earlyRewind = (0, 0)
                return
            }
            earlyRewind.count += 1
            earlyRewind.bytes += size
        } else if waiting.count - earlyRewind.count >= Self.pendingLimit {
            // Dropping a fresh stop while retaining its start could restart the microphone.
            waiting.removeAll { $0.frame.bus != 29 && item.received - $0.received >= Self.pendingLifetime }
            guard waiting.count - earlyRewind.count < Self.pendingLimit else { throw PendingInputOverflow() }
        }
        waiting.append(item)
    }
}

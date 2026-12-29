import Foundation

public struct Peer: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
}

public enum Link: String, Codable, Sendable, CaseIterable {
    case ble = "BLE"
    case mfi = "MFi"
}

/// All mutable state is confined to GlassesRuntime. A reconnect always creates a new session.
final class DeviceSession {
    enum Input: Sendable {
        case status(Data), bonded, subscribed, bytes(Link, Data)
    }

    enum Action: Equatable {
        case save(Registration), bond, subscribe, readStatus, ready
        case write(Link, Data), deliver(Link, Frame), invalid(Link, WireError)
        case acknowledged(Link, UInt16, UInt8)
    }

    private enum Step {
        case checking, bonding, subscribing, authenticating, verifying, ready
    }

    let id: UUID
    let peer: Peer
    private let selected: Bool
    private let identity: AppIdentity?
    private(set) var registration: Registration?
    private var handshake: Handshake?
    private var step = Step.checking
    private var decoders: [Link: FrameDecoder] = [:]
    private var next: UInt16 = 0
    private var waiting: [(Link, Frame)] = []
    private var recent: [(Link, Frame)] = []

    init(id: UUID = UUID(), peer: Peer, saved: Registration?, selected: Bool, identity: AppIdentity? = nil) {
        self.id = id
        self.peer = peer
        self.selected = selected
        self.registration = saved
        self.identity = identity
    }

    var isReady: Bool { step == .ready }
    var serial: String? { handshake?.serial }

    func reset(_ link: Link) {
        decoders[link] = nil
        recent.removeAll { $0.0 == link }
        waiting.removeAll { $0.0 == link }
    }

    func accept(_ input: Input) throws -> [Action] {
        switch (step, input) {
        case (.checking, .status(let bytes)):
            let status = try PairingStatus(bytes)
            if let registration, registration.id != peer.id { throw PairingError.differentGlasses }
            switch try status.action(for: registration, selected: selected) {
            case .bond:
                let client = try registration?.client ?? Handshake.random(count: 6)
                let record = Registration(id: peer.id, name: peer.name, address: status.address,
                                          client: client, confirmed: false)
                registration = record
                step = .bonding
                return [.save(record), .bond]
            case .authenticate:
                step = .subscribing
                return [.subscribe]
            }

        case (.bonding, .bonded):
            step = .subscribing
            return [.subscribe]

        case (.subscribing, .subscribed):
            guard let registration else { throw PairingError.selectionRequired }
            let exchange = Handshake(registration, identity: identity)
            handshake = exchange
            step = .authenticating
            return [try packet(bus: 16, payload: exchange.hello.encoded)]

        case (.verifying, .status(let bytes)):
            let status = try PairingStatus(bytes)
            guard var record = registration,
                  try status.action(for: record, selected: false) == .authenticate
            else { throw PairingError.authenticationFailed }
            var actions: [Action] = []
            if !record.confirmed {
                record.confirmed = true
                registration = record
                actions.append(.save(record))
            }
            step = .ready
            actions.append(.ready)
            actions += waiting.map(Action.deliver)
            waiting.removeAll()
            return actions

        case (_, .bytes(let link, let data)):
            var result: [Action] = []
            for decoded in decoders[link, default: FrameDecoder()].append(data) {
                switch decoded {
                case .success(let frame): result += try receive(frame, on: link)
                case .failure(let error): result.append(.invalid(link, error))
                }
            }
            return result
        default: throw PairingError.unexpectedState
        }
    }

    func packet(bus: UInt8, payload: Data, on link: Link = .ble, needsAck: Bool = true) throws -> Action {
        next &+= 1
        let frame = Frame(number: next, bus: bus, payload: payload, needsAck: needsAck)
        return .write(link, try frame.encode())
    }

    private func receive(_ frame: Frame, on link: Link) throws -> [Action] {
        if frame.isAck { return [.acknowledged(link, frame.number, frame.bus)] }
        var actions: [Action] = []
        if let ack = frame.acknowledgment {
            actions.append(.write(link, try ack.encode()))
            if recent.contains(where: { $0 == (link, frame) }) { return actions }
            recent.append((link, frame))
            if recent.count > 32 { recent.removeFirst() }
        }
        if frame.bus == 16 && link == .ble && step == .authenticating {
            for field in try TLV.parse(frame.payload) where [0x11, 0x19, 0x21].contains(field.tag) {
                if let reply = try handshake?.receive(field) {
                    actions.append(try packet(bus: 16, payload: reply.encoded))
                }
                if handshake?.authenticated == true {
                    step = .verifying
                    actions.append(.readStatus)
                }
            }
        } else if isReady {
            actions.append(.deliver(link, frame))
        } else if frame.bus != 16 {
            // Bound memory while a restored subscription is already receiving data.
            guard waiting.count < 128 else { throw WireError.tooLarge }
            waiting.append((link, frame))
        }
        return actions
    }
}

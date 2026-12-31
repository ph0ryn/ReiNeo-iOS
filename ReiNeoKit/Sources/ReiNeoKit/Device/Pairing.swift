import CryptoKit
import Foundation
import Security

struct Registration: Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let address: Data
    let client: Data
    var confirmed: Bool
}

public struct SetupFailure: LocalizedError, Equatable, Sendable {
    public let message: String
    public let requiresExplanation: Bool
    public var errorDescription: String? { message }
}

enum PairingError: LocalizedError, Equatable {
    case differentOwner, differentGlasses, registrationLost, selectionRequired
    case authenticationFailed, challenge, unexpectedState, randomFailed

    var requiresExplanation: Bool {
        switch self {
        case .differentOwner, .differentGlasses, .challenge, .randomFailed, .unexpectedState: true
        case .registrationLost, .selectionRequired, .authenticationFailed: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .differentOwner:
            "These glasses are already paired. Unlink them in the original app, or select them while the blue pairing light pulses. If you can’t, contact RayNeo support at service@rayneo.com."
        case .differentGlasses: "The connected glasses don’t match your saved pair."
        case .registrationLost: "The glasses are no longer paired. Select them again to pair."
        case .selectionRequired: "Choose the glasses you want to pair."
        case .authenticationFailed: "The glasses couldn’t verify this connection."
        case .challenge: "The glasses require a valid app certificate."
        case .unexpectedState: "The glasses reported an unexpected pairing state."
        case .randomFailed: "The iPhone couldn’t create a pairing identifier."
        }
    }
}

struct PairingStatus {
    enum Action { case bond, authenticate }
    let address: Data
    let state: UInt8
    let allowsNewAccountBind: Bool
    let owner: Data

    init(_ data: Data) throws {
        var status = data
        address = Data(try status.take(6))
        guard let flags = status.popFirst() else { throw WireError.truncated }
        state = flags & 0x0f
        allowsNewAccountBind = flags >> 4 == 1
        owner = Data(try status.take(6))
    }

    func action(for saved: Registration?, selected: Bool, pairingClient: Data? = nil) throws -> Action {
        if let saved, saved.address != address { throw PairingError.differentGlasses }
        switch state {
        case 0:
            guard selected else {
                throw saved == nil ? PairingError.selectionRequired : PairingError.registrationLost
            }
            return .bond
        case 2 where allowsNewAccountBind:
            // The case can enable pairing while the glasses still report the previous owner.
            guard selected else { throw PairingError.selectionRequired }
            return .bond
        case 2:
            let client = saved?.client ?? (selected ? pairingClient : nil)
            guard client == owner else { throw PairingError.differentOwner }
            return .authenticate
        default: throw PairingError.unexpectedState
        }
    }
}

struct AppIdentity: Sendable {
    let certificate: Data
    let privateKey: P256.Signing.PrivateKey
}

/// One handshake per physical connection. Device registration is confirmed with a separate GATT read.
struct Handshake {
    private enum Stage { case identifying, proof, certificate(Data), complete }
    private let registration: Registration
    private let identity: AppIdentity?
    private var stage: Stage = .identifying
    private(set) var serial: String?

    init(_ registration: Registration, identity: AppIdentity? = nil) {
        self.registration = registration
        self.identity = identity
    }

    var authenticated: Bool {
        if case .complete = stage { return true }
        return false
    }

    func hello(reconnecting: Bool) -> TLV {
        let iosDeviceType: UInt8 = 1
        let fields = [
            TLV(16, [identity == nil ? 1 : 2]), TLV(17, registration.client),
            TLV(18, "iPhone".utf8), TLV(19, [iosDeviceType]), TLV(22, "Apple".utf8),
            TLV(23, "iPhone".utf8), TLV(27, [reconnecting ? 2 : 1]),
        ]
        return TLV(0x11, fields.flatMap(\.encoded))
    }

    @discardableResult
    mutating func receive(_ message: TLV) throws -> TLV? {
        let values = try TLV.parse(message.value)
        var fields: [UInt8: Data] = [:]
        for field in values {
            guard fields.updateValue(field.value, forKey: field.tag) == nil else { throw WireError.malformed }
        }

        switch (stage, message.tag) {
        case (.identifying, 0x11):
            guard fields[17] == registration.address else { throw PairingError.differentGlasses }
            serial = fields[20].flatMap { String(data: $0, encoding: .utf8) }
            if let identity {
                guard let nonce = fields[28], nonce.count == 16,
                      let id = fields[29], id.count == 4, let serial = fields[20], !serial.isEmpty,
                      !identity.certificate.isEmpty, identity.certificate.count <= 65000
                else { throw PairingError.challenge }
                var transcript = Data("RAYNEO_APP_AUTH_V1".utf8) + [0, 1] + id + nonce
                transcript.appendBE(UInt16(serial.count))
                transcript.append(serial)
                let signature = try identity.privateKey.signature(for: transcript)
                stage = .certificate(id)
                let proof = [TLV(16, [1]), TLV(17, id), TLV(18, identity.certificate), TLV(19, signature.rawRepresentation)]
                return TLV(0x20, proof.flatMap(\.encoded))
            }
            guard fields[28] == nil, fields[29] == nil else { throw PairingError.challenge }
            let random = try Self.random(count: 4)
            let hash = proof(random)
            stage = .proof
            return TLV(0x18, TLV(16, random).encoded + TLV(17, hash).encoded)

        case (.proof, 0x19):
            guard let random = fields[16], random.count == 4,
                  let value = fields[17], value.count == 32,
                  value == proof(random)
            else { throw PairingError.authenticationFailed }
            stage = .complete

        case (.certificate(let id), 0x21):
            guard let responseID = fields[17], responseID.count == 4 else { throw PairingError.challenge }
            guard responseID == id else { return nil }
            guard fields[16] == Data([0]) else { throw PairingError.authenticationFailed }
            stage = .complete

        default: throw PairingError.unexpectedState
        }
        return nil
    }

    private func proof(_ random: Data) -> Data {
        let salt = Data([0x07,0x12,0xc8,0xad,0x27,0x74,0x41,0x95,0xde,0x5f,0xa1,0xea,0x6d,0x02,0x5f,0xb8])
        return Data(SHA256.hash(data: random + registration.client + registration.address + salt))
    }

    static func random(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw PairingError.randomFailed
        }
        return Data(bytes)
    }
}

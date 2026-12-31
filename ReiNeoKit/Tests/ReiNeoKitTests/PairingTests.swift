import CryptoKit
import Foundation
import Testing
@testable import ReiNeoKit

struct PairingTests {
    let address = Data([2,3,4,5,6,7])
    let client = Data([2,4,6,8,10,12])
    let id = UUID()

    func record(confirmed: Bool = true) -> Registration {
        Registration(id: id, name: "RayNeo", address: address, client: client, confirmed: confirmed)
    }

    @Test(arguments: [false, true])
    func deviceInformationIdentifiesIOSOnFirstPairingAndReconnect(confirmed: Bool) throws {
        let hello = Handshake(record(confirmed: confirmed)).hello(reconnecting: confirmed)
        #expect(hello.tag == 0x11)
        let fields = try TLV.parse(hello.value)
        #expect(fields.filter { $0.tag == 0x13 } == [TLV(0x13, [1])])
        #expect(fields.contains(TLV(0x1b, [confirmed ? 2 : 1])))
    }

    @Test func unboundGlassesRequireSelectionToPair() throws {
        let status = try PairingStatus(address + [0] + Data(repeating: 0, count: 6))
        #expect(try status.action(for: nil, selected: true) == .bond)
        #expect(throws: PairingError.selectionRequired) { try status.action(for: nil, selected: false) }
        #expect(throws: PairingError.registrationLost) { try status.action(for: record(), selected: false) }
        #expect(throws: WireError.self) { try PairingStatus(Data(count: 12)) }
    }

    @Test func casePairingModeStartsANewPairOnlyAfterSelection() throws {
        let previous = Data(repeating: 9, count: 6)
        let status = try PairingStatus(address + [0x12] + previous + Data(count: 7))
        #expect(try status.action(for: nil, selected: true) == .bond)
        #expect(try status.action(for: nil, selected: true, pairingClient: client) == .bond)
        #expect(throws: PairingError.selectionRequired) {
            try status.action(for: record(), selected: false)
        }
        let other = try PairingStatus(client + [0x12] + previous)
        #expect(throws: PairingError.differentGlasses) {
            try other.action(for: record(), selected: true)
        }
        let unknown = try PairingStatus(address + [0x11] + previous)
        #expect(throws: PairingError.unexpectedState) { try unknown.action(for: nil, selected: true) }
        let reserved = try PairingStatus(address + [0x22] + previous)
        #expect(throws: PairingError.differentOwner) { try reserved.action(for: nil, selected: true) }
    }

    @Test func neverAdoptsAnotherPhonesRegistration() throws {
        let existing = try PairingStatus(address + [2] + client)
        #expect(try existing.action(for: record(), selected: false) == .authenticate)
        #expect(throws: PairingError.differentOwner) { try existing.action(for: nil, selected: true) }
        #expect(throws: PairingError.differentOwner) {
            try existing.action(for: nil, selected: false, pairingClient: client)
        }
        let foreign = try PairingStatus(address + [2] + address)
        #expect(throws: PairingError.differentOwner) {
            try foreign.action(for: nil, selected: true, pairingClient: client)
        }
        #expect(throws: PairingError.differentOwner) { try foreign.action(for: record(), selected: true) }
        let other = try PairingStatus(client + [2] + client)
        #expect(throws: PairingError.differentGlasses) { try other.action(for: record(), selected: false) }
    }

    @Test func issuingAProofIsNotConfirmation() throws {
        var session = Handshake(record())
        let identity = TLV(0x11, TLV(17, address).encoded + TLV(20, "serial".utf8).encoded)
        let proof = try #require(try session.receive(identity))
        #expect(proof.tag == 0x18)
        #expect(!session.authenticated)
        let malformed = TLV(0x19, TLV(16, [1,2,3,4]).encoded + TLV(17, Data(count:32)).encoded)
        #expect(throws: PairingError.authenticationFailed) { try session.receive(malformed) }
        #expect(!session.authenticated)
    }

    @Test func neverDowngradesAChallengeOrAcceptsAnUnexpectedDevice() {
        var session = Handshake(record())
        let challenge = TLV(0x11, TLV(17, address).encoded + TLV(28, Data(count: 16)).encoded)
        #expect(throws: PairingError.challenge) { try session.receive(challenge) }
        #expect(throws: PairingError.differentGlasses) {
            try session.receive(TLV(0x11, TLV(17, client).encoded))
        }
    }

    @Test func certificateProofIsBoundToThePeerSessionAndSerial() throws {
        let key = P256.Signing.PrivateKey()
        let cert = AppIdentity(certificate: Data([1,2,3]), privateKey: key)
        var session = Handshake(record(), identity: cert)
        let nonce = Data(0..<16)
        let sessionID = Data([1,2,3,4])
        let fields = [TLV(17, address), TLV(20, "XYZ".utf8), TLV(28, nonce), TLV(29, sessionID)]
        let proof = try #require(try session.receive(TLV(0x11, fields.flatMap(\.encoded))))
        #expect(proof.tag == 0x20)
        let bytes = try #require(TLV.parse(proof.value).first(where: { $0.tag == 19 })?.value)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: bytes)
        var transcript = Data("RAYNEO_APP_AUTH_V1".utf8) + [0, 1] + sessionID + nonce
        transcript.append(contentsOf: [0,3,88,89,90])
        #expect(key.publicKey.isValidSignature(signature, for: transcript))
        let status = TLV(16, [0]).encoded
        try session.receive(TLV(0x21, status + TLV(17, [4,3,2,1]).encoded))
        #expect(!session.authenticated)
        try session.receive(TLV(0x21, status + TLV(17, sessionID).encoded))
        #expect(session.authenticated)
    }
}

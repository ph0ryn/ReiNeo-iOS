import CryptoKit
import Foundation
import Testing

@testable import ReiNeoKit

struct DeviceSessionTests {
    @Test func acknowledgmentsMatchADeviceNumberAndBusAcrossBothLinksOnlyOnce() throws {
        let session = DeviceSession(peer: peer, saved: nil, selected: true)
        let now = ContinuousClock.now
        _ = try session.packet(bus: 15, payload: Data(), on: .ble, now: now)
        _ = try session.packet(bus: 14, payload: Data(), on: .mfi, needsAck: false, now: now)
        #expect(session.delivery.pending == 1)
        let other = Frame(number: 1, bus: 6, payload: Data(), isAck: true)
        #expect(try session.accept(.bytes(.mfi, other.encode())).isEmpty)
        let ack = Frame(number: 1, bus: 15, payload: Data(), isAck: true)
        let first = try session.accept(.bytes(.mfi, ack.encode()), now: now.advanced(by: .milliseconds(25)))
        #expect(first == [.acknowledged(.mfi, 1, 15)])
        #expect(session.delivery.confirmed == 1)
        #expect(session.delivery.pending == 0)
        #expect(session.delivery.lastMilliseconds == 25)
        #expect(try session.accept(.bytes(.ble, ack.encode())).isEmpty)
        #expect(session.delivery.confirmed == 1)
    }

    @Test func timeoutsNeverReplayCommandsAndMFiLossLeavesBLEPending() throws {
        let session = DeviceSession(peer: peer, saved: nil, selected: true)
        let now = ContinuousClock.now
        _ = try session.packet(bus: 6, payload: Data(), on: .mfi, now: now)
        _ = try session.packet(bus: 15, payload: Data(), now: now)
        #expect(session.delivery.pending == 2)
        session.reset(.mfi)
        #expect(session.delivery.pending == 1)
        #expect(session.delivery.unconfirmed == 1)
        #expect(session.expireRequests(at: now.advanced(by: .seconds(4))) == 0)
        #expect(session.expireRequests(at: now.advanced(by: .seconds(5))) == 1)
        #expect(session.delivery.pending == 0)
        #expect(session.delivery.unconfirmed == 2)
        let late = Frame(number: 2, bus: 15, payload: Data(), isAck: true)
        #expect(try session.accept(.bytes(.ble, late.encode()), now: now.advanced(by: .seconds(6))).isEmpty)
        #expect(session.delivery.confirmed == 0)
    }
    let peer = Peer(id: UUID(), name: "RayNeo")
    let address = Data([2, 3, 4, 5, 6, 7])
    let client = Data([2, 4, 6, 8, 10, 12])

    @Test func firstPairingSubscribesWithOnlyAnInMemoryRegistration() throws {
        let session = DeviceSession(peer: peer, saved: nil, selected: true)
        #expect(session.stepDescription == "checking pairing status")
        #expect(!TraceCapture.sensitive(session.stepDescription))
        let actions = try session.accept(.status(address + [0] + Data(count: 6)))
        let saved = try #require(session.registration)
        #expect(saved.address == address)
        #expect(saved.client.count == 6)
        #expect(!saved.confirmed)
        #expect(actions == [.saveClient(saved.client), .subscribe])
        #expect(session.stepDescription == "subscribing to BLE notifications")
        #expect(!TraceCapture.sensitive(session.stepDescription))
        #expect(!session.isReady)
    }

    @Test(arguments: [true, false], [UInt8(0), 0x12])
    func firstPairingWaitsForOwnerReadbackAndRequiredApproval(requiresAuthorization: Bool, flags: UInt8) throws {
        let session = DeviceSession(peer: peer, saved: nil, selected: true,
            requiresAuthorization: requiresAuthorization, pairingClient: client)
        let previous = Data(repeating: flags == 0 ? 0 : 9, count: 6)
        #expect(try session.accept(.status(address + [flags] + previous)) == [.subscribe])
        var saved = try #require(session.registration)
        #expect(saved.client == client)
        #expect(!saved.confirmed)
        let hello = try session.accept(.subscribed)
        let ignored = try Frame(number: 19, bus: 16, payload: TLV(0x17, [2]).encoded).encode()
        #expect(try session.accept(.bytes(.ble, ignored)) == [.diagnostic("Ignored bus 16 tag 0x17")])
        let identity = TLV(0x11, TLV(17, address).encoded)
        let response = try Frame(number: 20, bus: 16, payload: identity.encoded).encode()
        let challenge = try session.accept(.bytes(.ble, response))
        #expect(session.stepDescription == "authenticating with glasses")
        #expect(!TraceCapture.sensitive(session.stepDescription))
        #expect(hello.last == .diagnostic("Handshake sent 0x11"))
        #expect(challenge.first == .diagnostic("Handshake received 0x11"))
        #expect(challenge.last == .diagnostic("Handshake sent 0x18"))
        try #require(hello.count == 2 && challenge.count == 3)
        for action in [hello[0], challenge[1]] {
            guard case .write(.ble, let data) = action else {
                Issue.record("Expected a BLE pairing frame")
                return
            }
            var decoder = FrameDecoder()
            let frame = try #require(try decoder.append(data).first?.get())
            #expect(frame.bus == 16 && !frame.needsAck)
            if action == hello[0] {
                let info = try #require(try TLV.parse(frame.payload).first)
                let fields = try TLV.parse(info.value)
                #expect(fields.contains(TLV(17, client)))
                #expect(fields.contains(TLV(27, [1])))
            }
        }
        #expect(session.delivery.pending == 0)
        let proof = try session.accept(.bytes(.ble, confirmation(saved.client)))
        #expect(proof == [.diagnostic("Handshake received 0x19"), .bond])
        #expect(session.stepDescription == "waiting for Bluetooth pairing")
        #expect(!TraceCapture.sensitive(session.stepDescription))
        #expect(try session.accept(.bonded) == [.readStatus])
        #expect(session.stepDescription == "verifying registration")
        #expect(!TraceCapture.sensitive(session.stepDescription))
        #expect(try session.accept(.status(address + [flags] + previous)) == [.retryReadStatus])
        #expect(session.registration == saved)
        #expect(!session.isReady)
        let incoming = Frame(number: 21, bus: 19, payload: Message(type: 1).encoded)
        #expect(try session.accept(.bytes(.ble, incoming.encode())).isEmpty)
        saved.confirmed = true
        let actions = try session.accept(.status(address + [2] + saved.client))
        let expected: [DeviceSession.Action] = [.save(saved), .ready, .deliver(.ble, incoming)]
        if requiresAuthorization {
            #expect(actions == [.needsAuthorization])
            #expect(session.registration?.confirmed == false)
            #expect(!session.isReady)
            #expect(session.stepDescription == "waiting for iOS approval")
            #expect(!TraceCapture.sensitive(session.stepDescription))
            #expect(try session.finishAuthorization() == expected)
        } else {
            #expect(actions == expected)
        }
        #expect(session.isReady)
        #expect(session.stepDescription == "connected")
        #expect(!TraceCapture.sensitive(session.stepDescription))
        #expect(session.expireRequests(at: .now.advanced(by: .seconds(6))) == 0)
        #expect(session.delivery.unconfirmed == 0)
    }

    func confirmation(_ client: Data) throws -> Data {
        let nonce = Data([1, 2, 3, 4])
        let salt = Data([7, 18, 200, 173, 39, 116, 65, 149, 222, 95, 161, 234, 109, 2, 95, 184])
        let digest = SHA256.hash(data: nonce + client + address + salt)
        let proof = TLV(0x19, TLV(16, nonce).encoded + TLV(17, digest).encoded)
        return try Frame(number: 5, bus: 16, payload: proof.encoded).encode()
    }

    @Test func certificatePairingWaitsForTheMatchingSessionBeforeBonding() throws {
        let identity = AppIdentity(certificate: Data([1, 2, 3]), privateKey: P256.Signing.PrivateKey())
        let session = DeviceSession(peer: peer, saved: nil, selected: true, identity: identity, pairingClient: client)
        #expect(try session.accept(.status(address + [0] + Data(count: 6))) == [.subscribe])
        #expect(try session.accept(.subscribed).last == .diagnostic("Handshake sent 0x11"))
        let id = Data([1, 2, 3, 4])
        let fields = [TLV(17, address), TLV(20, "XYZ".utf8), TLV(28, Data(count: 16)), TLV(29, id)]
        let challenge = TLV(0x11, fields.flatMap(\.encoded))
        let frame = Frame(number: 1, bus: 16, payload: challenge.encoded)
        #expect(try session.accept(.bytes(.ble, frame.encode())).last == .diagnostic("Handshake sent 0x20"))
        func reply(_ sessionID: Data) throws -> DeviceSession.Input {
            let result = TLV(0x21, TLV(16, [0]).encoded + TLV(17, sessionID).encoded)
            return .bytes(.ble, try Frame(number: 2, bus: 16, payload: result.encoded).encode())
        }
        #expect(try session.accept(reply(Data(count: 4))) == [.diagnostic("Handshake received 0x21")])
        #expect(try session.accept(reply(id)) == [.diagnostic("Handshake received 0x21"), .bond])
        #expect(try session.accept(.bonded) == [.readStatus])
    }

    private func verifyingSession(firstPairing: Bool = true) throws -> DeviceSession {
        let saved = Registration(id: peer.id, name: peer.name, address: address, client: client, confirmed: true)
        let session = DeviceSession(peer: peer, saved: saved, selected: true)
        let initial = address + [firstPairing ? 0 : 2] + client
        #expect(try session.accept(.status(initial)) == [.subscribe])
        _ = try session.accept(.subscribed)
        let identity = TLV(0x11, TLV(17, address).encoded)
        _ = try session.accept(.bytes(.ble, Frame(number: 1, bus: 16, payload: identity.encoded).encode()))
        let proof = try session.accept(.bytes(.ble, confirmation(client)))
        #expect(proof == [.diagnostic("Handshake received 0x19"), firstPairing ? .bond : .readStatus])
        if firstPairing { #expect(try session.accept(.bonded) == [.readStatus]) }
        return session
    }

    @Test func initialReadbackBoundsRetriesAndRejectsMismatchedRegistrations() throws {
        let session = try verifyingSession()
        let pending = DeviceSession.Input.status(address + [0] + Data(count: 6))
        for _ in 0..<20 {
            #expect(try session.accept(pending) == [.retryReadStatus])
            #expect(!session.isReady)
            #expect(session.registration?.confirmed == false)
        }
        #expect(throws: PairingError.authenticationFailed) { try session.accept(pending) }
        #expect(!session.isReady)
        #expect(throws: PairingError.differentOwner) {
            try verifyingSession().accept(.status(address + [2] + address))
        }
        #expect(throws: PairingError.differentGlasses) {
            try verifyingSession().accept(.status(client + [0] + client))
        }
        #expect(throws: PairingError.unexpectedState) {
            try verifyingSession().accept(.status(address + [1] + client))
        }
        #expect(throws: PairingError.registrationLost) {
            try verifyingSession(firstPairing: false).accept(pending)
        }
    }

    @Test func earlyMessagesAreAcknowledgedButOnlyDeliveredAfterVerification() throws {
        let saved = Registration(id: peer.id, name: peer.name, address: address, client: client, confirmed: true)
        let session = DeviceSession(peer: peer, saved: saved, selected: false)
        let status = address + [2] + client
        #expect(try session.accept(.status(status)) == [.subscribe])
        _ = try session.accept(.subscribed)
        let expired = Frame(number: 2, bus: 19, payload: Message(type: 1, text: "old").encoded)
        _ = try session.accept(.bytes(.mfi, expired.encode()), now: .now.advanced(by: .seconds(-20)))
        let request = Frame(number: 3, bus: 19, payload: Message(type: 1).encoded, needsAck: true)
        let ack = try #require(request.acknowledgment)
        #expect(try session.accept(.bytes(.ble, request.encode())) == [.write(.ble, try ack.encode())])
        let identity = TLV(0x11, TLV(17, address).encoded)
        _ = try session.accept(.bytes(.ble, Frame(number: 4, bus: 16, payload: identity.encoded).encode()))
        let confirmation = try confirmation(client)
        #expect(try session.accept(.bytes(.ble, confirmation)) == [.diagnostic("Handshake received 0x19"), .readStatus])
        #expect(!session.isReady)
        let result = try session.accept(.status(status))
        #expect(session.isReady)
        #expect(result == [.ready, .deliver(.ble, request)])
        #expect(try session.accept(.bytes(.ble, request.encode())) == [.write(.ble, try ack.encode())])
        #expect(try session.accept(.bytes(.mfi, request.encode())) == [.write(.mfi, try ack.encode())])
    }

    @Test func expiredReportsFreeSpaceWithoutDiscardingFreshRewindOrControlFrames() throws {
        let saved = Registration(id: peer.id, name: peer.name, address: address, client: client, confirmed: true)
        let session = DeviceSession(peer: peer, saved: saved, selected: false)
        let status = address + [2] + client
        let now = ContinuousClock.now
        _ = try session.accept(.status(status))
        _ = try session.accept(.subscribed)
        let old = try Frame(number: 1, bus: 15, payload: Data()).encode()
        for _ in 0..<127 { _ = try session.accept(.bytes(.ble, old), now: now - .seconds(5)) }
        let first = Frame(number: 2, bus: 15, payload: Data([1]))
        let clip = Frame(number: 3, bus: 29, payload: Data([2]))
        let last = Frame(number: 4, bus: 19, payload: Data([3]))
        for frame in [first, clip, last] {
            #expect(try session.accept(.bytes(.ble, frame.encode()), now: now).isEmpty)
        }
        let identity = TLV(0x11, TLV(17, address).encoded)
        _ = try session.accept(.bytes(.ble, Frame(number: 5, bus: 16, payload: identity.encoded).encode()))
        _ = try session.accept(.bytes(.ble, confirmation(client)))
        let delivered = try session.accept(.status(status), now: now)
        #expect(delivered == [.ready, .deliver(.ble, first), .deliver(.ble, clip), .deliver(.ble, last)])
    }

    @Test func linksDoNotSharePartialFramesOrReceiveAcknowledgmentsForEachOther() throws {
        let session = DeviceSession(peer: peer, saved: nil, selected: true)
        let frame = Frame(number: 1, bus: 6, payload: Data("{}".utf8), needsAck: true)
        let bytes = try frame.encode()
        #expect(try session.accept(.bytes(.ble, bytes.prefix(6))).isEmpty)
        let ack = try #require(frame.acknowledgment).encode()
        #expect(try session.accept(.bytes(.mfi, bytes)) == [.write(.mfi, ack)])
        #expect(try session.accept(.bytes(.ble, bytes.dropFirst(6))) == [.write(.ble, ack)])
    }
}

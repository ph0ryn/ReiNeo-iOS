import Foundation
import Network
import Testing

@testable import ReiNeoKit

struct MuseSocketTests {
    @Test func endpointsAreRestrictedToTheTwoMuseServicesAndTheirStandardPort() {
        #expect(MuseDestination("api.muse.ai", port: 443) == .api)
        #expect(MuseDestination("HATCH.metaaivm.com", port: 443) == .runtime)
        for host in [
            "", "127.0.0.1", "muse.ai", "api.muse.ai.local", "api.muse.ai\0", "api.muse.ai.", "api.muse.ai ",
            "api.muse.ai@invalid.example", "https://api.muse.ai", "hatch.metaaivm.com:443", "api.muse.aİ",
        ] {
            #expect(MuseDestination(host, port: 443) == nil)
        }
        #expect(MuseDestination("api.muse.ai", port: 80) == nil)
    }

    @Test func resolvedAddressesMustBeRoutableAndLiteralEvenForTrustedNames() {
        for address in [
            "localhost", "api.muse.ai", "0.0.0.0", "10.0.0.1", "100.64.0.1", "100.127.255.254", "127.0.0.1",
            "169.254.1.1", "172.16.0.0", "172.31.255.255", "192.168.0.1", "192.0.0.1", "192.0.2.10",
            "192.88.99.1", "198.18.1.1", "198.19.255.1", "198.51.100.1", "203.0.113.22", "224.0.0.1",
            "239.255.255.255", "240.0.0.0", "255.255.255.255", "::", "::1", "::ffff:10.0.0.1",
            "fc00::1", "fe80::12", "ff02::1", "2001:db8::10", "2002:a00:1::", "2001:1::1",
            "3fff:fff::1", "64:ff9b::7f00:1", "64:ff9b::c0a8:1",
        ] {
            #expect(!MuseDestination.isPublic(NWEndpoint.Host(address)), "\(address)")
        }
        for address in [
            "1.1.1.1", "8.8.8.8", "100.63.255.255", "172.32.0.0", "2606:4700:4700::1111",
            "2001:4860:4860::8888", "64:ff9b::808:808",
        ] {
            #expect(MuseDestination.isPublic(NWEndpoint.Host(address)), "\(address)")
        }
    }

    @Test(.timeLimit(.minutes(1))) func realTCPStreamMovesOpaqueBytesInBothDirectionsWithoutReadingPastDemand()
        async throws
    {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let listener = try NWListener(using: params)
        defer { listener.cancel() }
        let (ports, ready) = AsyncThrowingStream<NWEndpoint.Port, Error>.makeStream()
        let (incoming, accepts) = AsyncStream<NWConnection>.makeStream()
        listener.stateUpdateHandler = { status in
            switch status {
            case .ready:
                if let port = listener.port {
                    ready.yield(port)
                    ready.finish()
                }
            case .failed(let error): ready.finish(throwing: error)
            default: break
            }
        }
        listener.newConnectionHandler = { connection in accepts.yield(connection) }
        listener.start(queue: .global())
        var iterator = ports.makeAsyncIterator()
        let port = try #require(try await iterator.next())
        let client = MuseSocket(NWConnection(host: .ipv4(.loopback), port: port, using: .tcp))
        defer { client.cancel() }
        async let open: Void = client.start()
        var peer = incoming.makeAsyncIterator()
        let connection = try #require(await peer.next())
        let server = MuseSocket(connection)
        defer { server.cancel() }
        try await server.start()
        try await open
        let payload = Data((0..<2401).map { UInt8(truncatingIfNeeded: $0) })
        try await client.send(payload)
        var bytes = Data()
        while bytes.count < payload.count {
            let read = try await server.read(maximum: 969)
            #expect(!read.end && (1...969).contains(read.bytes.count))
            bytes.append(read.bytes)
        }
        #expect(bytes == payload)
        try await server.send(Data([0xab, 0, 0xff]))
        var reply = Data()
        while reply.count < 3 {
            let part = try await client.read(maximum: 1024)
            try #require(!part.end)
            reply.append(part.bytes)
        }
        #expect(reply == Data([0xab, 0, 0xff]))
        server.cancel()
        do {
            let last = try await client.read(maximum: 1024)
            #expect(last.bytes.isEmpty && last.end)
        } catch let error as NWError {
            #expect(error == .posix(.ECONNRESET))
        }
    }
}

import Darwin
import Foundation
import Network

/// The glasses negotiate TLS themselves. Only pin TCP connections to resolved service addresses.
enum MuseDestination: String, Sendable {
    case api = "api.muse.ai"
    case runtime = "hatch.metaaivm.com"

    init?(_ name: String, port: UInt16) {
        guard port == 443, name.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        self.init(rawValue: name.lowercased())
    }

    static func isPublic(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address): return isPublicIPv4(address.rawValue)
        case .ipv6(let address):
            let bytes = address.rawValue
            if bytes.starts(with: [0, 0x64, 0xff, 0x9b] + [UInt8](repeating: 0, count: 8)) {
                return isPublicIPv4(Data(bytes.suffix(4)))
            }
            // Limit native IPv6 to global unicast, excluding special assignments and documentation.
            guard bytes[0] & 0xe0 == 0x20 else { return false }
            if bytes.starts(with: [0x20, 0x01]), bytes[2] < 2 || bytes[2...3].elementsEqual([0x0d, 0xb8]) {
                return false
            }
            if bytes.starts(with: [0x20, 0x02]) { return false }
            if bytes.starts(with: [0x3f, 0xff]), bytes[2] < 16 { return false }
            return true
        case .name: return false
        @unknown default: return false
        }
    }

    private static func isPublicIPv4(_ bytes: Data) -> Bool {
        switch (bytes[0], bytes[1], bytes[2]) {
        case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _),
            (172, 16...31, _), (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _),
            (198, 18...19, _), (198, 51, 100), (203, 0, 113), (224..., _, _):
            false
        default: true
        }
    }

    func addresses() async throws -> [NWEndpoint.Host] {
        // getaddrinfo may block in the system resolver. Don't occupy the runtime or
        // the cooperative thread pool while other features are processing audio.
        let addresses = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: resolve()) }
        }
        try Task.checkCancellation()
        guard !addresses.isEmpty else { throw MuseConnectionError.noAddress }
        return addresses
    }

    private func resolve() -> [NWEndpoint.Host] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(rawValue, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }
        var result: [NWEndpoint.Host] = []
        var cursor = list
        while let address = cursor?.pointee {
            cursor = address.ai_next
            guard let socket = address.ai_addr else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard
                getnameinfo(socket, address.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST)
                    == 0
            else {
                continue
            }
            let literal = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            let host = NWEndpoint.Host(literal)
            if Self.isPublic(host) && !result.contains(host) { result.append(host) }
        }
        return result
    }
}

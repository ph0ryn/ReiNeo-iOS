import Darwin
import Foundation
import Network

package struct RelayBindError: LocalizedError, Sendable {
    package let message: String
    package var errorDescription: String? { message }
}

package struct TailscaleInterface: Sendable, Equatable, Hashable {
    package let name: String
    package let index: UInt32
    package let address: String

    package init(name: String, index: UInt32, address: String) {
        self.name = name
        self.index = index
        self.address = address
    }
}

package enum TailscaleNetwork {
    package enum Resolution: Sendable, Equatable {
        case found(TailscaleInterface)
        case none
        case ambiguous([TailscaleInterface])
    }

    package static func interfaces() -> [TailscaleInterface] {
        var raw: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&raw) == 0, let head = raw else { return [] }
        defer { freeifaddrs(head) }

        var found: Set<TailscaleInterface> = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            let required = IFF_UP | IFF_RUNNING | IFF_POINTOPOINT
            guard (flags & required) == required,
                let sockaddr = entry.pointee.ifa_addr,
                sockaddr.pointee.sa_family == UInt8(AF_INET)
            else { continue }

            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let converted = sockaddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                var address = sin.pointee.sin_addr
                return inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count))
            }
            guard converted != nil else { continue }
            let address = String(
                decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                as: UTF8.self)
            guard TailscaleAddress.isValid(address) else { continue }

            let name = String(cString: entry.pointee.ifa_name)
            let index = if_nametoindex(name)
            guard index != 0 else { continue }
            found.insert(TailscaleInterface(name: name, index: index, address: address))
        }
        return found.sorted { ($0.name, $0.address) < ($1.name, $1.address) }
    }

    package static func resolve(_ candidates: [TailscaleInterface] = interfaces()) -> Resolution {
        switch candidates.count {
        case 0: .none
        case 1: .found(candidates[0])
        default: .ambiguous(candidates)
        }
    }

    package static func selectedInterface(_ candidates: [TailscaleInterface] = interfaces()) throws -> TailscaleInterface {
        switch resolve(candidates) {
        case .found(let interface): return interface
        case .none: throw RelayBindError(message: "Tailscale isn’t connected on this iPhone.")
        case .ambiguous(let list):
            let ips = list.map(\.address).joined(separator: ", ")
            throw RelayBindError(message: "Multiple Tailscale interfaces detected (\(ips)).")
        }
    }

    package static func ipv4String(from endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return ipv4String(address)
        case .ipv6(let address): return address.asIPv4.flatMap(ipv4String)
        case .name: return nil
        @unknown default: return nil
        }
    }

    package static func ipv4String(_ address: IPv4Address) -> String? {
        let bytes = Array(address.rawValue)
        guard bytes.count == 4 else { return nil }
        return bytes.map(String.init).joined(separator: ".")
    }

    package static func isAllowedRemote(_ endpoint: NWEndpoint) -> Bool {
        guard let ip = ipv4String(from: endpoint) else { return false }
        return TailscaleAddress.isValid(ip)
    }
}

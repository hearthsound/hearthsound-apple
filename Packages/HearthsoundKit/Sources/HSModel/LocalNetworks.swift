// SPDX-License-Identifier: MPL-2.0
// LocalNetworks: tells whether a host is on a network the device is directly connected to.
import Foundation

/// The networks the device is directly connected to.
///
/// Local network privacy covers the addresses on Wi-Fi and other
/// broadcast-capable interfaces, but not those behind a router, a VPN or the
/// cellular network. Looking a host up here does not need local network access.
package enum LocalNetworks {
    /// One directly connected network: an address of the device and its network mask.
    package struct Subnet: Sendable, Equatable {
        /// The device's address on the network, 4 or 16 bytes.
        package let address: [UInt8]
        /// The network mask, as long as the address.
        package let mask: [UInt8]

        /// Creates a network.
        package init(address: [UInt8], mask: [UInt8]) {
            self.address = address
            self.mask = mask
        }

        /// Whether another address is on this network.
        package func contains(_ other: [UInt8]) -> Bool {
            guard other.count == address.count, mask.count == address.count else { return false }
            return address.indices.allSatisfy { address[$0] & mask[$0] == other[$0] & mask[$0] }
        }
    }

    /// Reports whether a host is on a directly connected network.
    ///
    /// A name ending in `.local` always is. Another name is resolved first.
    ///
    /// - Parameter host: A host name or IP address.
    /// - Returns: True when one of the host's addresses is on a local network.
    package static func contain(host: String) async -> Bool {
        let name = host.lowercased()
        if name.hasSuffix(".local") || name.hasSuffix(".local.") { return true }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let subnets = connected()
                continuation.resume(returning: addresses(of: host).contains { isLocal($0, on: subnets) })
            }
        }
    }

    /// Reports whether an address is on one of some networks.
    ///
    /// - Parameters:
    ///   - address: The address, 4 or 16 bytes.
    ///   - subnets: The directly connected networks.
    /// - Returns: True for an address on a network, and for every IPv6 link-local address.
    package static func isLocal(_ address: [UInt8], on subnets: [Subnet]) -> Bool {
        if address.count == 16, address[0] == 0xfe, address[1] & 0xc0 == 0x80 { return true }
        return subnets.contains { $0.contains(address) }
    }

    /// Resolves a host to its IP addresses, which blocks the calling thread.
    private static func addresses(of host: String) -> [[UInt8]] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }
        return sequence(first: first, next: { $0.pointee.ai_next }).compactMap { entry in
            entry.pointee.ai_addr.flatMap { bytes(of: $0, family: $0.pointee.sa_family) }
        }
    }

    /// Reads the networks of every active broadcast-capable interface.
    private static func connected() -> [Subnet] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { entry in
            let flags = Int32(bitPattern: entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_BROADCAST != 0,
                  let address = entry.pointee.ifa_addr, let mask = entry.pointee.ifa_netmask,
                  let addressBytes = bytes(of: address, family: address.pointee.sa_family),
                  let maskBytes = bytes(of: mask, family: address.pointee.sa_family)
            else { return nil }
            return Subnet(address: addressBytes, mask: maskBytes)
        }
    }

    /// Reads the IP address bytes of a socket address.
    ///
    /// A network mask can be stored without its trailing zero bytes, so bytes past its length read as zero.
    ///
    /// - Parameters:
    ///   - address: The socket address.
    ///   - family: The address family to read it as.
    /// - Returns: 4 or 16 bytes; nil for a family other than IPv4 and IPv6.
    private static func bytes(of address: UnsafePointer<sockaddr>, family: sa_family_t) -> [UInt8]? {
        let start: Int
        let count: Int
        switch Int32(family) {
        case AF_INET:
            start = MemoryLayout<sockaddr_in>.offset(of: \.sin_addr) ?? 4
            count = 4
        case AF_INET6:
            start = MemoryLayout<sockaddr_in6>.offset(of: \.sin6_addr) ?? 8
            count = 16
        default:
            return nil
        }
        let raw = UnsafeRawPointer(address)
        let length = Int(address.pointee.sa_len)
        return (start..<start + count).map { $0 < length ? raw.load(fromByteOffset: $0, as: UInt8.self) : 0 }
    }
}

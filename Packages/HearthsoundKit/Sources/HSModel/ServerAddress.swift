// SPDX-License-Identifier: MPL-2.0
// ServerAddress: turns what a user types into candidate server base URLs.
import Darwin
import Foundation

/// Builds candidate server base URLs from a typed address.
public enum ServerAddress {
    /// The candidate base URLs for an address, in the order to try them.
    ///
    /// Trims whitespace, drops user info, query, fragment and trailing slashes,
    /// and keeps a path prefix. An explicit `http://` or `https://` address
    /// gives that one URL. Another explicit scheme or an address without a
    /// host gives an empty list. An address without a scheme tries `https`
    /// first, and `http` second when the host is local.
    ///
    /// - Parameter input: The text the user typed.
    /// - Returns: The candidate URLs in probe order.
    public static func candidates(for input: String) -> [URL] {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if let marker = trimmed.range(of: "://") {
            let scheme = trimmed[..<marker.lowerBound].lowercased()
            guard scheme == "http" || scheme == "https" else { return [] }
            let rest = String(trimmed[marker.upperBound...])
            guard let url = sanitized(scheme: scheme, rest: rest) else { return [] }
            return [url]
        }

        guard let secure = sanitized(scheme: "https", rest: trimmed) else { return [] }
        var result = [secure]
        if let host = URLComponents(url: secure, resolvingAgainstBaseURL: false)?.host,
           isLocal(host: host),
           let plain = sanitized(scheme: "http", rest: trimmed) {
            result.append(plain)
        }
        return result
    }

    /// Whether a host is on the local network or loopback.
    ///
    /// Local hosts are `localhost`, `.local` names, single-label names,
    /// 10/8, 172.16/12, 192.168/16, 127/8, 169.254/16, 100.64/10, `::1`,
    /// `fc00::/7` and `fe80::/10`.
    ///
    /// - Parameter host: The host name or literal, with or without brackets.
    /// - Returns: `true` when the host is local.
    public static func isLocal(host rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let zone = host.firstIndex(of: "%") {
            host = String(host[..<zone])
        }
        if host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return false }
        if host == "localhost" { return true }
        if host.hasSuffix(".local") { return true }
        if let bytes = ipv4Bytes(host) {
            return isLocalIPv4(bytes)
        }
        if let bytes = ipv6Bytes(host) {
            return isLocalIPv6(bytes)
        }
        return !host.contains(".")
    }

    /// Parses a numeric IPv4 literal into its four bytes.
    private static func ipv4Bytes(_ host: String) -> [UInt8]? {
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    /// Parses an IPv6 literal into its sixteen bytes.
    private static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    /// Whether four IPv4 bytes are in a local range.
    private static func isLocalIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        let first = bytes[0]
        let second = bytes[1]
        switch first {
        case 10, 127:
            return true
        case 172:
            return (16...31).contains(second)
        case 192:
            return second == 168
        case 169:
            return second == 254
        case 100:
            return (64...127).contains(second)
        default:
            return false
        }
    }

    /// Whether sixteen IPv6 bytes are in a local range.
    private static func isLocalIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        let loopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
        if loopback { return true }
        if bytes[0] & 0xFE == 0xFC { return true }
        if bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 { return true }
        return false
    }

    /// Builds a clean URL from a scheme and the rest of an address.
    private static func sanitized(scheme: String, rest: String) -> URL? {
        guard var components = URLComponents(string: "\(scheme)://\(rest)") else { return nil }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        guard let host = components.host, !host.isEmpty else { return nil }
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path
        return components.url
    }
}

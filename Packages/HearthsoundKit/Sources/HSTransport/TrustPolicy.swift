// SPDX-License-Identifier: MPL-2.0
// TrustPolicy: lock-protected certificate pins and per-task trust results.
import Foundation
import HSModel

/// Thread-safe certificate pins and per-task trust results.
///
/// Pins are keyed by `host:port` (the host lowercased), with the port
/// defaulted by scheme when a URL is given.
package final class TrustPolicy: @unchecked Sendable {
    /// A recorded trust failure for one task.
    package struct RecordedTrust: Sendable {
        /// The certificate the server presented.
        package let details: CertificateDetails
        /// Whether the certificate's public key changed from the pin.
        package let changed: Bool
    }

    private let lock = NSLock()
    private var pins: [String: String] = [:]
    private var recorded: [Int: RecordedTrust] = [:]

    /// Creates an empty policy.
    package init() {}

    /// The dictionary key for a host and port.
    package static func key(host: String, port: Int) -> String {
        "\(host.lowercased()):\(port)"
    }

    /// The effective port of a URL, defaulting by scheme.
    package static func port(of url: URL) -> Int {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return 0
        }
    }

    /// Pins a public key for a host and port.
    ///
    /// - Parameters:
    ///   - publicKeySHA256: The lowercase hex SHA-256 of the public key bytes.
    ///   - host: The server host.
    ///   - port: The server port.
    package func setPin(_ publicKeySHA256: String, host: String, port: Int) {
        lock.lock()
        pins[Self.key(host: host, port: port)] = publicKeySHA256.lowercased()
        lock.unlock()
    }

    /// Pins a public key for an address URL.
    ///
    /// - Parameters:
    ///   - publicKeySHA256: The lowercase hex SHA-256 of the public key bytes.
    ///   - address: The server address; its default port follows the scheme.
    package func setPin(_ publicKeySHA256: String, for address: URL) {
        guard let host = address.host else { return }
        setPin(publicKeySHA256, host: host, port: Self.port(of: address))
    }

    /// Returns the pinned public key for a host and port, when one exists.
    package func pin(host: String, port: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return pins[Self.key(host: host, port: port)]
    }

    /// Removes the pin for a host and port.
    package func removePin(host: String, port: Int) {
        lock.lock()
        pins.removeValue(forKey: Self.key(host: host, port: port))
        lock.unlock()
    }

    /// Records why a task's server trust failed.
    ///
    /// - Parameters:
    ///   - details: The certificate the server presented.
    ///   - changed: Whether its public key differs from the pin.
    ///   - taskIdentifier: The URL session task the record belongs to.
    package func record(_ details: CertificateDetails, changed: Bool, forTask taskIdentifier: Int) {
        lock.lock()
        recorded[taskIdentifier] = RecordedTrust(details: details, changed: changed)
        lock.unlock()
    }

    /// Removes and returns the recorded trust failure for a task, if any.
    package func takeRecorded(forTask taskIdentifier: Int) -> RecordedTrust? {
        lock.lock()
        defer { lock.unlock() }
        return recorded.removeValue(forKey: taskIdentifier)
    }
}

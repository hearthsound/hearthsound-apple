// SPDX-License-Identifier: MPL-2.0
// LocalNetworkCheck: waits for the system to report whether the app may reach a server on the local network.
import dnssd
import Foundation
import HSModel
import Network

/// Waits for the system to report whether the app may reach a server on the local network.
///
/// The system has no call that returns this. Searching for a Bonjour service
/// needs the same permission. The system holds the search while its question is
/// open and reports a denial to it, and it opens a waiting connection once
/// access is allowed. The service type must be listed under
/// `NSBonjourServices` in the app's Info.plist.
public struct LocalNetworkCheck: Sendable {
    /// Posted when the app becomes inactive.
    private let resignedActive: Notification.Name
    /// Posted when the app becomes active.
    private let becameActive: Notification.Name

    /// Creates a check.
    ///
    /// - Parameters:
    ///   - resignedActive: The notification posted when the app becomes inactive.
    ///   - becameActive: The notification posted when the app becomes active.
    public init(resignedActive: Notification.Name, becameActive: Notification.Name) {
        self.resignedActive = resignedActive
        self.becameActive = becameActive
    }

    /// Waits until the system reports whether the app may reach a server.
    ///
    /// A server outside the local network needs no permission, so it is
    /// reported as allowed at once and never causes the system's question. The
    /// simulator has no local network privacy.
    ///
    /// ```swift
    /// let access = await check.access(to: URL(string: "https://192.168.1.6")!)
    /// ```
    ///
    /// - Parameter address: The server's address.
    /// - Returns: Whether a request can be sent, access is denied or the server does not answer.
    public func access(to address: URL) async -> LocalNetworkAccess {
        #if targetEnvironment(simulator)
        return .allowed
        #else
        let defaultPort = address.scheme?.lowercased() == "https" ? 443 : 80
        guard let host = address.host,
              let number = UInt16(exactly: address.port ?? defaultPort),
              let port = NWEndpoint.Port(rawValue: number)
        else { return .allowed }

        let (events, continuation) = AsyncStream<LocalNetworkEvent>.makeStream()
        let center = NotificationCenter.default
        let observers = [
            center.addObserver(forName: resignedActive, object: nil, queue: nil) { _ in continuation.yield(.inactive) },
            center.addObserver(forName: becameActive, object: nil, queue: nil) { _ in continuation.yield(.active) },
        ]
        var attempt: Attempt?
        defer {
            attempt?.cancel()
            observers.forEach { center.removeObserver($0) }
            continuation.finish()
        }
        guard await LocalNetworks.contain(host: host) else { return .allowed }
        return await LocalNetworkAccess.decided(by: events) {
            attempt?.cancel()
            attempt = Attempt(host: NWEndpoint.Host(host), port: port) { continuation.yield($0) }
        }
        #endif
    }
}

/// One attempt to reach a server on the local network.
///
/// The search always starts before the connection. That way the search is what
/// brings up the system's question, and a denial it reports is the answer.
private final class Attempt: Sendable {
    private let browser = NWBrowser(for: .bonjour(type: "_hearthsound._tcp", domain: nil), using: NWParameters())
    private let connection: NWConnection
    private let monitor = NWPathMonitor()

    /// Starts an attempt.
    ///
    /// - Parameters:
    ///   - host: The server's host.
    ///   - port: The server's port.
    ///   - report: Called with each event.
    init(host: NWEndpoint.Host, port: NWEndpoint.Port, report: @escaping @Sendable (LocalNetworkEvent) -> Void) {
        let options = NWProtocolTCP.Options()
        // The limit of the first request to a server.
        options.connectionTimeout = 10
        let connection = NWConnection(host: host, port: port, using: NWParameters(tls: nil, tcp: options))
        self.connection = connection
        let queue = DispatchQueue(label: "app.hearthsound.LocalNetworkCheck")

        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .ready:
                report(.connected)
            case .failed:
                report(.failed)
            case .waiting(let error):
                if !Self.isBlocked(error, path: connection?.currentPath) { report(.failed) }
            default:
                break
            }
        }
        browser.stateUpdateHandler = { state in
            switch state {
            case .setup, .cancelled:
                break
            case .waiting(let error) where Self.isPolicyDenied(error):
                report(.denied)
            default:
                if connection.state == .setup { connection.start(queue: queue) }
            }
        }
        monitor.pathUpdateHandler = { path in
            if path.status == .unsatisfied { report(.offline) }
        }
        monitor.start(queue: queue)
        browser.start(queue: queue)
    }

    /// Stops the attempt.
    func cancel() {
        browser.cancel()
        connection.cancel()
        monitor.cancel()
    }

    /// Whether an error is the system's denial of local network access.
    private static func isPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { return Int(code) == kDNSServiceErr_PolicyDenied }
        return false
    }

    /// Whether a connection waits because local network access is not allowed yet.
    ///
    /// The path does not always name the reason, for example while a VPN is on.
    /// The error is then the one of an interface that is down.
    private static func isBlocked(_ error: NWError, path: NWPath?) -> Bool {
        if path?.unsatisfiedReason == .localNetworkDenied || isPolicyDenied(error) { return true }
        if case .posix(.ENETDOWN) = error { return true }
        return false
    }
}

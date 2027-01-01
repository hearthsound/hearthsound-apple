// SPDX-License-Identifier: MPL-2.0
// LocalNetworkCheck: reports how local network privacy affected a connection attempt.
import Foundation
import HSModel
import Network

/// Checks how local network privacy affects a TCP connection to a server.
///
/// The iOS question about local network access appears the first time the app
/// reaches a local address. While it is open, a connection waits for the
/// answer and the app is inactive. This check follows one connection and
/// reports what the answer was.
public struct LocalNetworkCheck: Sendable {
    /// Reports whether the app is active right now.
    private let isAppActive: @MainActor @Sendable () -> Bool

    /// Creates a checker.
    ///
    /// - Parameter isAppActive: Reports whether the app is active right now.
    public init(isAppActive: @escaping @MainActor @Sendable () -> Bool) {
        self.isAppActive = isAppActive
    }

    /// Tests a TCP connection to `host:port` and reports how local network
    /// privacy affected it.
    ///
    /// A connection that is not blocked returns `notBlocked` after 3 seconds.
    /// A blocked connection that becomes ready, fails, or waits for another
    /// reason returns `granted`. A blocked connection whose app stays active
    /// for 2 seconds without a break returns `denied`, because the iOS
    /// question makes the app inactive while it is open. A cancelled task
    /// returns `notBlocked`.
    ///
    /// - Parameters:
    ///   - host: The server host.
    ///   - port: The server port.
    /// - Returns: How local network privacy affected the connection.
    public func access(host: String, port: Int) async -> LocalNetworkAccess {
        guard !host.isEmpty, port > 0, port <= Int(UInt16.max),
              let endpointPort = NWEndpoint.Port(rawValue: UInt16(port))
        else {
            return .notBlocked
        }
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: endpointPort,
            using: .tcp
        )
        let queue = DispatchQueue(label: "app.hearthsound.LocalNetworkCheck")
        let (events, continuation) = AsyncStream<Event>.makeStream()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed:
                continuation.yield(.connectable)
            case .preparing:
                continuation.yield(.checkPath)
            case .waiting:
                let denied = connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                continuation.yield(denied ? .blocked : .connectable)
            default:
                break
            }
        }
        let ticker = DispatchSource.makeTimerSource(queue: queue)
        ticker.schedule(deadline: .now(), repeating: .milliseconds(250))
        ticker.setEventHandler {
            continuation.yield(.tick)
        }
        ticker.resume()
        connection.start(queue: queue)
        defer {
            connection.cancel()
            ticker.cancel()
            continuation.finish()
        }

        let clock = ContinuousClock()
        let start = clock.now
        var wasBlocked = false
        var activeSince: ContinuousClock.Instant?
        for await event in events {
            switch event {
            case .connectable:
                return wasBlocked ? .granted : .notBlocked
            case .blocked:
                wasBlocked = true
            case .checkPath:
                if wasBlocked, !isPathDenied(connection) {
                    return .granted
                }
            case .tick:
                let now = clock.now
                if !wasBlocked, now - start >= .seconds(3) {
                    return .notBlocked
                }
                guard wasBlocked else { continue }
                if await isAppActive() {
                    let since = activeSince ?? now
                    activeSince = since
                    if now - since >= .seconds(2) {
                        // The path reports the privacy block only while access is still off.
                        return isPathDenied(connection) ? .denied : .granted
                    }
                } else {
                    activeSince = nil
                }
            }
        }
        return .notBlocked
    }

    /// Whether the connection is blocked by local network privacy right now.
    ///
    /// - Parameter connection: The connection being checked.
    /// - Returns: True when its path reports `localNetworkDenied`.
    private func isPathDenied(_ connection: NWConnection) -> Bool {
        connection.currentPath?.unsatisfiedReason == .localNetworkDenied
    }
}

/// One event in the life of a checked connection.
private enum Event: Sendable {
    /// The connection became ready, failed, or waits for another reason.
    case connectable
    /// The connection waits because local network access is not allowed.
    case blocked
    /// The connection is preparing again, as after the privacy answer.
    case checkPath
    /// A quarter of a second passed.
    case tick
}

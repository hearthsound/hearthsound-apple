// SPDX-License-Identifier: MPL-2.0
// LocalNetworkCheck: detects whether local network access was denied by the user.
import Foundation
import Network

/// Checks whether a local network connection fails because local network
/// access is denied by system policy.
public struct LocalNetworkCheck: Sendable {
    /// Creates a checker.
    public init() {}

    /// Tests a TCP connection to `host:port` and reports whether it is blocked
    /// by local network denial.
    ///
    /// Waits up to 3 seconds for the connection to leave the preparing state.
    /// A connection that becomes ready, fails for another reason, or times out
    /// returns false.
    ///
    /// - Parameters:
    ///   - host: The server host.
    ///   - port: The server port.
    /// - Returns: True when the path reports `localNetworkDenied`.
    public func isLocalNetworkDenied(host: String, port: Int) async -> Bool {
        guard !host.isEmpty, port > 0, port <= Int(UInt16.max),
              let endpointPort = NWEndpoint.Port(rawValue: UInt16(port))
        else {
            return false
        }
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: endpointPort,
            using: .tcp
        )
        let queue = DispatchQueue(label: "app.hearthsound.LocalNetworkCheck")
        let once = OnceFlag()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let finish: @Sendable (Bool) -> Void = { result in
                once.run {
                    connection.cancel()
                    continuation.resume(returning: result)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready, .failed:
                    finish(false)
                case .waiting:
                    let denied = connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                    finish(denied)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3) {
                finish(false)
            }
        }
    }
}

/// A lock-protected flag ensuring a continuation resumes only once.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    /// Runs `body` only for the first caller.
    func run(_ body: () -> Void) {
        lock.lock()
        if claimed {
            lock.unlock()
            return
        }
        claimed = true
        lock.unlock()
        body()
    }
}

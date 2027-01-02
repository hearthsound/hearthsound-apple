// SPDX-License-Identifier: MPL-2.0
// LocalNetworkAccess: whether local network privacy lets the app reach a server, decided from system events.
import Foundation

/// Whether local network privacy lets the app reach a server.
public enum LocalNetworkAccess: Sendable, Equatable {
    /// Nothing keeps the app from sending a request.
    case allowed
    /// The listener denied local network access.
    case denied
    /// Access is not denied, and the server does not answer.
    case unreachable
}

/// Something the system reported while the app waits for local network access.
public enum LocalNetworkEvent: Sendable, Equatable {
    /// The app became inactive, which the system's question causes.
    case inactive
    /// The app became active again, as after the question closed.
    case active
    /// The system denies local network access.
    case denied
    /// The connection to the server is open.
    case connected
    /// The connection to the server failed for a reason other than local network access.
    case failed
    /// The device has no network.
    case offline
}

extension LocalNetworkAccess {
    /// Waits for the system event that decides whether the app has access.
    ///
    /// While the app is inactive the system's question may be open, so a denial
    /// or a failure reported then does not count. The system is asked again
    /// when the app becomes active. An open question is waited for without a
    /// time limit.
    ///
    /// ```swift
    /// let access = await LocalNetworkAccess.decided(by: events) { startAsking() }
    /// ```
    ///
    /// - Parameters:
    ///   - events: What the system reports, in order, starting while the app is active.
    ///   - ask: Starts asking the system, in place of any attempt before.
    /// - Returns: The access; `unreachable` when the task was cancelled.
    public static func decided(
        by events: AsyncStream<LocalNetworkEvent>,
        ask: () -> Void
    ) async -> LocalNetworkAccess {
        var isActive = true
        ask()
        for await event in events {
            switch event {
            case .inactive:
                isActive = false
            case .active:
                isActive = true
                ask()
            case .denied:
                if isActive { return .denied }
            case .failed:
                if isActive { return .unreachable }
            case .connected, .offline:
                return .allowed
            }
        }
        return .unreachable
    }
}

// SPDX-License-Identifier: MPL-2.0
// NetworkMonitor: publishes network path changes from NWPathMonitor.
import Foundation
import HSModel
import Network

/// Watches the system's network path and yields whenever it changes.
///
/// The stream starts with the initial path update after `init`, then yields
/// once for every path update, keeping only the newest pending value.
public final class NetworkMonitor: @unchecked Sendable {
    /// A stream of network path changes.
    public let changes: AsyncStream<NetworkPath>

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "app.hearthsound.NetworkMonitor")
    private let continuation: AsyncStream<NetworkPath>.Continuation

    /// Creates a monitor and starts watching network path changes.
    public init() {
        let (stream, continuation) = AsyncStream<NetworkPath>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changes = stream
        self.continuation = continuation
        monitor.pathUpdateHandler = { [continuation] path in
            continuation.yield(NetworkPath(
                isSatisfied: path.status == .satisfied,
                isExpensive: path.isExpensive
            ))
        }
        monitor.start(queue: queue)
    }

    /// Stops monitoring and finishes the change stream.
    deinit {
        monitor.cancel()
        continuation.finish()
    }
}

// SPDX-License-Identifier: MPL-2.0
// NetworkMonitor: publishes network path changes from NWPathMonitor.
import Foundation
import Network

/// Watches the system's network path and yields whenever it changes.
///
/// The stream starts with the initial path update after `init`, then yields
/// once for every path update, keeping only the newest pending signal.
public final class NetworkMonitor: @unchecked Sendable {
    /// A stream of network path changes.
    public let changes: AsyncStream<Void>

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "app.hearthsound.NetworkMonitor")
    private let continuation: AsyncStream<Void>.Continuation

    /// Creates a monitor and starts watching network path changes.
    public init() {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changes = stream
        self.continuation = continuation
        monitor.pathUpdateHandler = { [continuation] _ in
            continuation.yield(())
        }
        monitor.start(queue: queue)
    }

    /// Stops monitoring and finishes the change stream.
    deinit {
        monitor.cancel()
        continuation.finish()
    }
}

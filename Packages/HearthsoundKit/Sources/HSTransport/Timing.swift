// SPDX-License-Identifier: MPL-2.0
// Timing: the monotonic clock protocol for timers and playback position.
import Foundation

/// A monotonic clock for timers, retries and playback position.
package protocol HSTiming: Sendable {
    /// Monotonic time in seconds since an arbitrary origin.
    var currentSeconds: TimeInterval { get }

    /// Suspends for `duration` seconds, throwing `CancellationError` when cancelled.
    func sleep(for duration: TimeInterval) async throws
}

/// The system clock, used by the app.
package struct SystemTiming: HSTiming {
    /// Creates the system clock.
    package init() {}

    /// Monotonic uptime in seconds.
    package var currentSeconds: TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    /// Suspends with the system sleep, which responds to task cancellation.
    package func sleep(for duration: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(max(0, duration)))
    }
}

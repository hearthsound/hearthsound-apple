// SPDX-License-Identifier: MPL-2.0
// Timeline: a pure linear position mapping for one playing segment.
import Foundation

/// The linear position of one playing segment.
///
/// The segment begins at a known song position when the clock had a known
/// reading; the position at a later clock reading advances at one second per
/// second.
package struct Timeline: Sendable, Equatable {
    private var startClock: TimeInterval?
    private var startPosition: TimeInterval = 0
    private(set) var token: Int?

    /// Creates an empty timeline at position zero.
    package init() {}

    /// Begins a segment at `position` when the clock reads `clock`.
    ///
    /// - Parameters:
    ///   - clock: The current monotonic time in seconds.
    ///   - position: The song position in seconds at that time.
    ///   - token: The play generation the segment belongs to.
    package mutating func begin(clock: TimeInterval, position: TimeInterval, token: Int) {
        startClock = clock
        startPosition = position
        self.token = token
    }

    /// The position at a clock reading.
    ///
    /// Before a segment begins, returns the starting position (zero initially).
    ///
    /// - Parameter clock: The monotonic time in seconds.
    /// - Returns: The non-negative position in seconds.
    package func position(at clock: TimeInterval) -> TimeInterval {
        guard let startClock else { return startPosition }
        return max(0, startPosition + (clock - startClock))
    }

    /// Whether the timeline belongs to a play generation.
    package func belongs(to token: Int) -> Bool {
        self.token == token
    }
}

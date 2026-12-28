// SPDX-License-Identifier: MPL-2.0
// AcquisitionTracker: the latest live acquisition of each track, shared by all song rows.
import Foundation
import HSEvents
import HSModel
import Observation

/// The latest live acquisition seen for each track, for progress display.
///
/// Completed, failed and cancelled acquisitions are dropped, because the row
/// state then comes from the track's availability again.
@MainActor
@Observable
package final class AcquisitionTracker {
    /// The latest live acquisition for each target track id.
    package private(set) var acquisitions: [String: Acquisition] = [:]

    /// Creates an empty tracker.
    package init() {}

    /// Applies one server event.
    ///
    /// - Parameter event: The event to apply.
    package func apply(_ event: ServerEvent) {
        guard case .acquisitionUpdated(let acquisition) = event else { return }
        let id = acquisition.targetID
        switch acquisition.state {
        case .completed, .failed, .cancelled:
            acquisitions.removeValue(forKey: id)
        default:
            acquisitions[id] = acquisition
        }
    }

    /// Drops every tracked acquisition, as after lost events.
    package func reset() {
        acquisitions = [:]
    }
}

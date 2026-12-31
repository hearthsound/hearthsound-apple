// SPDX-License-Identifier: MPL-2.0
// StationsModel: starts stations from menus and cards, and remembers recent start failures per seed.
import Foundation
import HSModel
import HSPlayback
import HSTransport
import Observation

/// Starts stations for the listener and remembers recent start failures by seed.
@MainActor
@Observable
package final class StationsModel {
    /// The seed whose start is in flight; the newest one wins when several asked.
    package private(set) var starting: StationSeed?
    /// Why starting a seed failed, kept for five seconds, by seed key.
    package private(set) var failures: [String: HSError] = [:]
    /// Called when the server asks for a new sign-in.
    package var onUnauthorized: (() -> Void)?

    /// How long a start failure stays visible, in seconds.
    package static let failureDuration: TimeInterval = 5

    private let playback: PlaybackController
    private let clock: any HSTiming
    private var failureTasks: [String: Task<Void, Never>] = [:]
    private var startToken = 0

    /// Creates a stations model for one player.
    ///
    /// - Parameters:
    ///   - playback: The player that starts the stations.
    ///   - clock: The clock for the failure timer.
    package init(playback: PlaybackController, clock: any HSTiming = SystemTiming()) {
        self.playback = playback
        self.clock = clock
    }

    /// Starts a station from a seed.
    ///
    /// A failure is remembered under the seed's key for five seconds and
    /// cleared when the seed is started again.
    ///
    /// - Parameter seed: The station seed.
    package func start(_ seed: StationSeed) async {
        startToken += 1
        let token = startToken
        starting = seed
        clearFailure(seed.key)
        let error = await playback.startStation(seed)
        if startToken == token, starting == seed {
            starting = nil
        }
        guard let error else { return }
        if error == .unauthorized {
            onUnauthorized?()
        }
        failures[seed.key] = error
        let clock = self.clock
        failureTasks[seed.key] = Task { [weak self] in
            do {
                try await clock.sleep(for: Self.failureDuration)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.failures[seed.key] = nil
            self?.failureTasks[seed.key] = nil
        }
    }

    /// Starts the station of a card, or pauses and resumes it when it is the
    /// station the player follows.
    ///
    /// A station that ran out starts anew when the player is idle.
    ///
    /// - Parameter station: The station card.
    package func toggle(_ station: Station) async {
        guard !isStarting(station.seed) else { return }
        if isActive(station.seed) {
            if playback.isPlayRequested {
                playback.pause()
            } else {
                playback.play()
            }
        } else {
            await start(station.seed)
        }
    }

    /// Whether the player follows a station of this seed.
    ///
    /// True also after the station ran out while its songs still play; a
    /// station that ran out and whose player is idle is not active.
    ///
    /// - Parameter seed: The station seed.
    /// - Returns: True when a tap on the card pauses or resumes.
    package func isActive(_ seed: StationSeed) -> Bool {
        guard let session = playback.station, session.seed == seed else { return false }
        if session.isExhausted, playback.phase == .idle { return false }
        return true
    }

    /// Whether a seed is starting now.
    ///
    /// - Parameter seed: The station seed.
    /// - Returns: True while the start is in flight.
    package func isStarting(_ seed: StationSeed) -> Bool {
        starting == seed
    }

    /// Clears the failure of one seed and cancels its timer.
    ///
    /// - Parameter key: The seed key.
    private func clearFailure(_ key: String) {
        failures[key] = nil
        failureTasks[key]?.cancel()
        failureTasks[key] = nil
    }

    /// Stops for sign-out: cancels the timers and clears every mark.
    package func stop() {
        for task in failureTasks.values {
            task.cancel()
        }
        failureTasks = [:]
        failures = [:]
        starting = nil
        startToken += 1
    }

}

// SPDX-License-Identifier: MPL-2.0
// PlayReporter: reports plays, playback states and queue declarations, and keeps pending plays.
import Foundation
import HSModel
import HSRestAPI
import HSStore
import HSTransport

/// Reports what the player does to the server and keeps counted plays that
/// could not be sent yet.
///
/// A play counts once per token at half the song or 240 seconds, whichever is
/// first. Counted plays are written to the library store before they are sent,
/// so they survive the app being closed. The queue is declared to the server
/// half a second after a song starts or the order changes.
@MainActor
package final class PlayReporter {
    /// How many refusals drop a pending play.
    private static let maximumAttempts = 3
    /// How old a play may be before the server refuses it.
    private static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    /// The delay before a changed queue is declared.
    private static let queueDelay: TimeInterval = 0.5
    /// How many upcoming songs a queue declaration sends.
    private static let queueLookahead = 50
    /// The position after which a play counts when a song is longer.
    private nonisolated static let floorThreshold: TimeInterval = 240

    private var rest: RestClient
    private let store: LibraryStore
    private let clock: any HSTiming
    private let now: @Sendable () -> Date
    private var startedToken: Int?
    private var startedSongID: String?
    private var startedAt: Date?
    private var counted = false
    private var startReports: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var drainPending = false
    /// Whether the reporter is finishing and starts no new drain.
    private var isFinishing = false
    /// The task that stores the newest counted play.
    private var storeTask: Task<Void, Never>?
    private var queueTask: Task<Void, Never>?
    private var queuedCurrent: String?
    private var queuedNext: [String] = []

    /// Creates a reporter.
    ///
    /// - Parameters:
    ///   - rest: The REST client for the reporting calls.
    ///   - store: The library store holding pending plays.
    ///   - clock: The clock for the queue declaration delay.
    ///   - now: The wall clock for start times and the play age.
    package init(
        rest: RestClient,
        store: LibraryStore,
        clock: any HSTiming = SystemTiming(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.rest = rest
        self.store = store
        self.clock = clock
        self.now = now
    }

    /// Replaces the REST client after the account's API key changes.
    ///
    /// - Parameter rest: The client carrying the new key.
    package func updateRest(_ rest: RestClient) {
        self.rest = rest
    }

    /// Reports that a song began playing for a token.
    ///
    /// The first call for a token remembers the start time and sends the start
    /// reports in order: a non-submitting scrobble, a `starting` report, then a
    /// `playing` report. Later calls for the same token do nothing.
    ///
    /// - Parameters:
    ///   - token: The play generation token.
    ///   - song: The playing song.
    package func started(token: Int, song: Song) {
        guard startedToken != token else { return }
        startedToken = token
        startedSongID = song.id
        let at = now()
        startedAt = at
        counted = false
        startReports?.cancel()
        let rest = self.rest
        let id = song.id
        startReports = Task {
            _ = try? await rest.scrobble(id: id, submission: false, at: at)
            _ = try? await rest.reportPlayback(
                id: id,
                state: .starting,
                position: 0,
                ignoresScrobble: true
            )
            _ = try? await rest.reportPlayback(
                id: id,
                state: .playing,
                position: 0,
                ignoresScrobble: false
            )
        }
    }

    /// Counts the current play once the position reaches the threshold.
    ///
    /// - Parameters:
    ///   - token: The play generation token.
    ///   - position: How far into the song playback is, in seconds.
    ///   - duration: The song's duration, when known.
    package func moved(token: Int, position: TimeInterval, duration: TimeInterval?) {
        guard token == startedToken, !counted,
              let songID = startedSongID, let startedAt
        else { return }
        guard Self.thresholdReached(position: position, duration: duration) else { return }
        counted = true
        let play = PendingPlay(
            id: UUID().uuidString.lowercased(),
            songID: songID,
            startedAt: startedAt,
            attempts: 0
        )
        storeTask = Task { [weak self] in
            guard let self else { return }
            await self.store.addPlay(play)
            self.drain()
        }
    }

    /// Reports that the started song paused.
    ///
    /// The song stays started so resuming does not report a new start.
    ///
    /// - Parameter position: How far into the song playback was, in seconds.
    package func paused(position: TimeInterval) {
        guard let songID = startedSongID else { return }
        sendStopped(id: songID, position: position)
    }

    /// Reports that the started song ended, stopped, failed or was replaced.
    ///
    /// - Parameter position: How far into the song playback was, in seconds.
    package func finished(position: TimeInterval) {
        guard let songID = startedSongID else { return }
        sendStopped(id: songID, position: position)
        startedToken = nil
        startedSongID = nil
        startedAt = nil
        counted = false
    }

    /// Declares the queue half a second after a change.
    ///
    /// Nothing is sent when no song follows. A newer change replaces the
    /// pending one.
    ///
    /// - Parameters:
    ///   - current: The playing song's client id, or nil when nothing plays.
    ///   - next: The client ids of the following songs, in order.
    package func queueChanged(current: String?, next: [String]) {
        queuedCurrent = current
        queuedNext = next
        queueTask?.cancel()
        queueTask = nil
        guard current != nil, !next.isEmpty else { return }
        queueTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: Self.queueDelay)
            } catch {
                return
            }
            guard !Task.isCancelled, let current = self.queuedCurrent else { return }
            let upcoming = Array(self.queuedNext.prefix(Self.queueLookahead))
            guard !upcoming.isEmpty else { return }
            _ = try? await self.rest.setQueue(current: current, next: upcoming)
        }
    }

    /// Finishes reporting for good when the session closes: stores the newest counted play, lets the
    /// running drain finish the play it is sending, and stops after five seconds at most.
    ///
    /// No new drain starts, so a play is never sent twice by two sessions.
    package func finish() async {
        isFinishing = true
        queueTask?.cancel()
        queueTask = nil
        startReports?.cancel()
        startReports = nil
        await storeTask?.value
        storeTask = nil
        guard let task = drainTask else { return }
        let timer = Task { [clock] in
            try? await clock.sleep(for: 5)
            task.cancel()
        }
        await task.value
        timer.cancel()
    }

    /// Sends stored pending plays oldest first, one drain at a time.
    package func drain() {
        guard !isFinishing else { return }
        guard drainTask == nil else {
            drainPending = true
            return
        }
        drainPending = false
        drainTask = Task { [weak self] in
            guard let self else { return }
            await self.runDrain()
            self.drainTask = nil
            if self.drainPending {
                self.drainPending = false
                self.drain()
            }
        }
    }

    /// Sends stored pending plays and waits for the drain to end or the timeout to pass.
    ///
    /// - Parameter timeout: How long to wait, in seconds; nil waits for the drain to end.
    package func drainAndWait(timeout: TimeInterval? = nil) async {
        drain()
        guard let task = drainTask else { return }
        guard let timeout else {
            await task.value
            return
        }
        let timer = Task { [clock] in
            try? await clock.sleep(for: timeout)
            task.cancel()
        }
        await task.value
        timer.cancel()
    }

    /// Whether a position reached the counting threshold of a song.
    ///
    /// - Parameters:
    ///   - position: How far into the song playback is, in seconds.
    ///   - duration: The song's duration, when known.
    /// - Returns: True once the play should count.
    nonisolated package static func thresholdReached(position: TimeInterval, duration: TimeInterval?) -> Bool {
        let half: TimeInterval
        if let duration, duration.isFinite, duration > 0 {
            half = duration / 2
        } else {
            half = floorThreshold
        }
        return position >= min(half, floorThreshold)
    }

    // MARK: - Helpers

    /// Sends a `stopped` report that never records a play, ignoring failures.
    private func sendStopped(id: String, position: TimeInterval) {
        let rest = self.rest
        Task {
            _ = try? await rest.reportPlayback(
                id: id,
                state: .stopped,
                position: position,
                ignoresScrobble: true
            )
        }
    }

    /// Sends pending plays oldest first until the list ends or an error stops it.
    private func runDrain() async {
        let plays = store.pendingPlays()
        for play in plays {
            if isFinishing || Task.isCancelled { return }
            if now().timeIntervalSince(play.startedAt) > Self.maximumAge {
                await store.removePlay(id: play.id)
                continue
            }
            do {
                try await rest.scrobble(id: play.songID, submission: true, at: play.startedAt)
                await store.removePlay(id: play.id)
            } catch let error as HSError {
                if Task.isCancelled || error == .cancelled { return }
                if Self.stopsDrain(error) { return }
                await countFailure(play)
            } catch {
                if Task.isCancelled { return }
                await countFailure(play)
            }
        }
    }

    /// Counts one refusal and drops the play after the last allowed attempt.
    private func countFailure(_ play: PendingPlay) async {
        if play.attempts + 1 >= Self.maximumAttempts {
            await store.removePlay(id: play.id)
        } else {
            await store.countAttempt(id: play.id)
        }
    }

    /// Whether an error means sending more plays now would fail as well.
    private static func stopsDrain(_ error: HSError) -> Bool {
        switch error {
        case .offline, .unreachable, .unavailable, .rateLimited, .unauthorized:
            return true
        default:
            return false
        }
    }
}

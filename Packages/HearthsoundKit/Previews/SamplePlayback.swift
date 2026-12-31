// SPDX-License-Identifier: MPL-2.0
// SamplePlayback: the waiting helper and the playing setup the player, queue and lyrics previews share.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import HSTestSupport

/// Shared playback setup for previews.
enum SamplePlayback {
    /// Waits until the condition holds, for up to a second.
    ///
    /// - Parameter condition: The condition to poll.
    @MainActor
    static func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<100 {
            if condition() {
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Starts a station and waits for its first song to play.
    ///
    /// - Parameters:
    ///   - session: The preview session.
    ///   - engine: The fake engine.
    ///   - seed: The station seed.
    ///   - position: Where the song plays.
    ///   - jumpToLast: Whether to jump to the last loaded station song and press Next,
    ///     so the player waits for more songs.
    @MainActor
    static func startStation(
        _ session: SessionModel,
        _ engine: FakeEngine,
        seed: StationSeed = .track("tr_1"),
        at position: TimeInterval = 42,
        jumpToLast: Bool = false
    ) async {
        _ = await session.playback.startStation(seed)
        await waitUntil { engine.loadRecords.count >= 1 }
        guard let token = engine.loadRecords.last?.item.token else { return }
        if jumpToLast {
            if let last = session.playback.queue.entries.last {
                session.playback.jump(to: last.id)
                await waitUntil { engine.loadRecords.count >= 2 }
            }
            session.playback.next()
            await waitUntil { session.playback.phase == .findingSongs }
            return
        }
        engine.emit(.playing, token: token)
        engine.emit(.duration(186), token: token)
        engine.emit(.position(position, received: nil), token: token)
        await waitUntil { session.playback.phase == .playing }
    }

    /// Queues songs, waits for the engine to load the current one and reports it playing at a position.
    ///
    /// - Parameters:
    ///   - session: The preview session.
    ///   - engine: The fake engine.
    ///   - songs: The queue.
    ///   - start: The index to start at.
    ///   - position: Where the song plays.
    @MainActor
    static func startPlaying(
        _ session: SessionModel,
        _ engine: FakeEngine,
        songs: [Song],
        startingAt start: Int = 0,
        at position: TimeInterval
    ) async {
        session.playback.play(songs, startingAt: start)
        await waitUntil { engine.loadRecords.count == 1 }
        guard let token = engine.loadRecords.first?.item.token else { return }
        engine.emit(.playing, token: token)
        engine.emit(.duration(songs[start].duration ?? 0), token: token)
        engine.emit(.position(position, received: nil), token: token)
        await waitUntil { session.playback.phase == .playing }
    }
}

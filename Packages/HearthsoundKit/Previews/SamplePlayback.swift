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

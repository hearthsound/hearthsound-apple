// SPDX-License-Identifier: MPL-2.0
// OfflinePlaybackTests: playback navigation when the server cannot be reached.
import Foundation
import HSModel
import HSPlayback
import HSRestAPI
import HSTestSupport
import Testing

/// A song for the offline tests.
private func offlineSong(_ id: String, availability: Availability = .remote) -> Song {
    Song(id: id, title: id, artists: [], duration: 120, availability: availability)
}

/// A stub handler answering stored-file lookups and streams for any song id.
private func offlineHandler() -> @Sendable (StubRequest) -> StubResponse {
    { request in
        if request.path.hasSuffix("/rest/getSong") {
            let id = request.formValues.first { $0.name == "id" }?.value ?? request.query.first { $0.name == "id" }?.value ?? ""
            return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
        }
        if request.path.hasSuffix("/rest/stream") {
            return audioResponse()
        }
        return envelope("")
    }
}

@Suite("Offline playback")
struct OfflinePlaybackTests {
    /// A queue without the server steps over songs that are not on the phone.
    @MainActor
    @Test func offlineNavigationFollowsSongsOnPhone() async throws {
        let harness = try PlaybackHarness(handler: offlineHandler())
        defer { harness.shutdown() }
        let songs = (0..<10).map { offlineSong("tr_\($0)") }
        let onPhone: Set<String> = ["tr_1", "tr_8"]
        harness.controller.playability = Playability(
            canPlay: { onPhone.contains($0.id) },
            isOnPhone: { onPhone.contains($0) },
            isServerReachable: { false }
        )
        harness.controller.play(songs, startingAt: 1)
        #expect(harness.controller.queue.currentIndex == 1)
        harness.controller.next()
        #expect(harness.controller.queue.currentIndex == 8)

        harness.controller.play(songs, startingAt: 8)
        harness.controller.previous()
        #expect(harness.controller.queue.currentIndex == 1)

        harness.controller.setRepeatMode(.all)
        harness.controller.play(songs, startingAt: 8)
        harness.controller.next()
        #expect(harness.controller.queue.currentIndex == 1)

        // Shuffle draws only from the songs on the phone.
        let start = try #require(harness.controller.shuffleStart(in: songs))
        #expect([1, 8].contains(start))
    }

    /// With nothing on the phone the queue ends instead of looping.
    @MainActor
    @Test func offlineQueueWithNothingOnPhoneEnds() async throws {
        let harness = try PlaybackHarness(handler: offlineHandler())
        defer { harness.shutdown() }
        let songs = (0..<3).map { offlineSong("tr_\($0)") }
        harness.controller.playability = Playability(
            canPlay: { _ in false },
            isOnPhone: { _ in false },
            isServerReachable: { false }
        )
        #expect(harness.controller.shuffleStart(in: songs) == nil)
        harness.controller.setRepeatMode(.all)
        harness.controller.play(songs, startingAt: 0)
        harness.controller.next()
        #expect(harness.controller.phase == .idle)
    }

    /// A lookup that fails because the server is gone jumps at once to the next song on the phone.
    @MainActor
    @Test func offlineLookupJumpsToLaterSongOnPhone() async throws {
        let harness = try PlaybackHarness(handler: offlineHandler())
        defer { harness.shutdown() }
        harness.controller.playability = Playability(
            canPlay: { $0.availability.isStored || $0.id == "tr_2" },
            isOnPhone: { $0 == "tr_2" },
            isServerReachable: { true }
        )
        let songs = [
            offlineSong("tr_0", availability: .local),
            offlineSong("tr_1"),
            offlineSong("tr_2"),
        ]
        var lost = 0
        harness.controller.onServerLost = { lost += 1 }
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        // The server disappears before the next song is looked up.
        harness.server.stop()
        harness.controller.next()
        await poll { harness.controller.queue.currentIndex == 2 }
        #expect(harness.controller.queue.currentIndex == 2)
        #expect(lost == 1)
    }

    /// The end of a song moves to the next song on the phone.
    @MainActor
    @Test func offlineEndOfSongAdvancesToNextOnPhone() async throws {
        let harness = try PlaybackHarness(handler: offlineHandler())
        defer { harness.shutdown() }
        let songs = [
            offlineSong("tr_0", availability: .local),
            offlineSong("tr_1"),
            offlineSong("tr_2", availability: .local),
        ]
        harness.controller.playability = Playability(
            canPlay: { $0.availability.isStored },
            isOnPhone: { _ in false },
            isServerReachable: { false }
        )
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        harness.engine.emit(.ended, token: token)
        await poll { harness.controller.queue.currentIndex == 2 }
        #expect(harness.controller.queue.currentIndex == 2)
    }
}

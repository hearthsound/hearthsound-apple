// SPDX-License-Identifier: MPL-2.0
// AutoplayTests: a queue at its end keeps playing with a station built from its last songs.
import Foundation
import HSModel
import HSPlayback
import HSTestSupport
import Testing

/// One queue item as the radio endpoints send it.
private func autoItem(_ id: String) -> String {
    "{\"id\":\"\(id)\",\"title\":\"Song \(id)\",\"artist\":\"Artist\",\"artistId\":\"ar_1\","
        + "\"album\":\"Album\",\"albumId\":\"al_1\",\"duration\":5,\"coverArt\":\"al_1\","
        + "\"availability\":\"local\",\"liked\":false,\"disliked\":false}"
}

/// A song for the ordinary queue.
private func autoSong(_ id: String) -> Song {
    Song(id: id, title: "Song \(id)", artists: [], duration: 120, availability: .local)
}

/// What the Autoplay stub answers.
private final class AutoplayPlan: @unchecked Sendable {
    var startReply: StubResponse = autoplayReply(items: (1...5).map { autoItem("tr_a\($0)") })
    var gate: DispatchSemaphore?
    var startBodies: [[String: Any]] = []
    var trackCount = 0
}

/// A queue-seeded radio start answer.
private func autoplayReply(items: [String]) -> StubResponse {
    let body = "{\"id\":\"rs_auto\",\"kind\":\"queue\",\"title\":\"Autoplay Radio\","
        + "\"seedId\":null,\"genre\":null,\"items\":[\(items.joined(separator: ","))]}"
    return StubResponse.data(Data(body.utf8), status: 200, headers: ["Content-Type": "application/json"])
}

/// A problem answer.
private func autoplayProblem(_ status: Int, _ code: String) -> StubResponse {
    let body = "{\"type\":\"https://hearthsound.app/problems/\(code)\",\"title\":\"Error\","
        + "\"status\":\(status),\"code\":\"\(code)\"}"
    return StubResponse.data(
        Data(body.utf8),
        status: status,
        headers: ["Content-Type": "application/problem+json"]
    )
}

/// The stub handler serving the radio start, stored songs and the stream.
private func autoplayHandler(_ plan: Locked<AutoplayPlan>) -> @Sendable (StubRequest) -> StubResponse {
    { request in
        if request.path.hasSuffix("/api/v1/radio") {
            let (reply, gate) = plan.update { plan -> (StubResponse, DispatchSemaphore?) in
                if let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] {
                    plan.startBodies.append(body)
                }
                let gate = plan.gate
                plan.gate = nil
                return (plan.startReply, gate)
            }
            gate?.wait()
            return reply
        }
        if request.path.contains("/api/v1/radio/"), request.path.hasSuffix("/tracks") {
            plan.update { $0.trackCount += 1 }
            return StubResponse.data(
                Data("{\"items\":[]}".utf8),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        if request.path.hasSuffix("/rest/getSong") {
            return songResponse(
                id: requestID(request) ?? "",
                contentType: "audio/flac",
                suffix: "flac",
                duration: 5
            )
        }
        if request.path.hasSuffix("/rest/stream") {
            return audioResponse()
        }
        return envelope("")
    }
}

@Suite("Autoplay")
struct AutoplayTests {
    /// Turning Autoplay on during a song that is not last asks for nothing; at
    /// the last song it starts a queue-seeded station from the last songs,
    /// newest first, excluding the queue.
    @MainActor
    @Test func startsAtLastSongWithQueueSeed() async throws {
        let plan = Locked(AutoplayPlan())
        let harness = try PlaybackHarness(handler: autoplayHandler(plan))
        defer { harness.shutdown() }

        harness.controller.play([autoSong("tr_1"), autoSong("tr_2")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        harness.controller.setAutoplay(true)
        #expect(harness.controller.isAutoplayOn)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(plan.get().startBodies.isEmpty)

        harness.controller.next()
        await poll { harness.engine.loadRecords.count == 2 }
        await poll { plan.get().startBodies.count == 1 }
        await poll { harness.controller.station != nil }
        let body = try #require(plan.get().startBodies.first)
        let seed = try #require(body["seed"] as? [String: Any])
        #expect(seed["kind"] as? String == "queue")
        #expect(seed["tracks"] as? [String] == ["tr_2", "tr_1"])
        #expect(body["exclude"] as? [String] == ["tr_1", "tr_2"])
        #expect(harness.controller.station?.seed == nil)
        let entries = harness.controller.queue.entries
        #expect(entries.count == 7)
        #expect(entries[1].song.id == "tr_2" && !entries[1].isHidden)
        #expect(entries[2...].allSatisfy { $0.isStation && $0.isHidden })
        #expect(harness.controller.queue.visibleCount == 2)

        // The station's first song plays after the last queue song.
        let token2 = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.ended, token: token2)
        await poll { harness.controller.queue.current?.id == "tr_a1" }
        #expect(harness.controller.isStationPlaying)
    }

    /// Turning Autoplay on at the last song starts the station at once.
    @MainActor
    @Test func turnedOnAtLastSongStarts() async throws {
        let plan = Locked(AutoplayPlan())
        let harness = try PlaybackHarness(handler: autoplayHandler(plan))
        defer { harness.shutdown() }

        harness.controller.play([autoSong("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        harness.controller.setAutoplay(true)
        await poll { harness.controller.station != nil }
        #expect(plan.get().startBodies.count == 1)
        #expect(harness.controller.queue.entries.count == 6)
        #expect(harness.controller.queue.current?.id == "tr_1")
        #expect(harness.controller.phase == .playing)
    }

    /// Turning Repeat All off during the last song starts Autoplay.
    @MainActor
    @Test func repeatAllOffAtLastSongStarts() async throws {
        let plan = Locked(AutoplayPlan())
        let harness = try PlaybackHarness(handler: autoplayHandler(plan))
        defer { harness.shutdown() }

        harness.controller.play([autoSong("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        harness.controller.setRepeatMode(.all)
        harness.controller.setAutoplay(true)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(plan.get().startBodies.isEmpty)
        #expect(harness.controller.station == nil)

        harness.controller.setRepeatMode(.off)
        await poll { harness.controller.station != nil }
        #expect(plan.get().startBodies.count == 1)
    }

    /// Clearing the upcoming songs during the last song starts Autoplay.
    @MainActor
    @Test func clearDuringLastSongStarts() async throws {
        let plan = Locked(AutoplayPlan())
        let harness = try PlaybackHarness(handler: autoplayHandler(plan))
        defer { harness.shutdown() }

        harness.controller.play([autoSong("tr_1"), autoSong("tr_2")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        harness.controller.setAutoplay(true)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(plan.get().startBodies.isEmpty)

        harness.controller.clearUpcoming()
        await poll { harness.controller.station != nil }
        #expect(plan.get().startBodies.count == 1)
        #expect(harness.controller.queue.current?.id == "tr_1")
    }

    /// With Repeat All on, Autoplay starts nothing and the queue wraps instead.
    @MainActor
    @Test func notWithRepeatAll() async throws {
        let plan = Locked(AutoplayPlan())
        let harness = try PlaybackHarness(handler: autoplayHandler(plan))
        defer { harness.shutdown() }

        harness.controller.play([autoSong("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        harness.controller.setRepeatMode(.all)
        harness.controller.setAutoplay(true)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(plan.get().startBodies.isEmpty)
        #expect(harness.controller.station == nil)
        #expect(harness.controller.stationNote == .autoplayNeedsRepeatOff)

        harness.controller.next()
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(harness.controller.queue.current?.id == "tr_1")
    }

    /// Turning Autoplay off removes only the upcoming songs of the Autoplay
    /// station; the playing song goes on.
    @MainActor
    @Test func offRemovesOnlyUpcomingStationSongs() async throws {
        let plan = Locked(AutoplayPlan())
        let harness = try PlaybackHarness(handler: autoplayHandler(plan))
        defer { harness.shutdown() }

        harness.controller.play([autoSong("tr_1"), autoSong("tr_2")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }
        harness.controller.setAutoplay(true)
        harness.controller.next()
        await poll { harness.engine.loadRecords.count == 2 }
        await poll { harness.controller.station != nil }
        #expect(harness.controller.queue.entries.count == 7)
        let playingToken = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: playingToken)
        await poll { harness.controller.phase == .playing }

        harness.controller.setAutoplay(false)
        #expect(harness.controller.station == nil)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_2"])
        #expect(harness.controller.queue.current?.id == "tr_2")
        #expect(harness.controller.phase == .playing)
        #expect(harness.controller.allowsRepeatAll)
    }

    /// Turning Autoplay off during a listener's station leaves the station and
    /// its songs alone.
    @MainActor
    @Test func offLeavesListenersStationAlone() async throws {
        let plan = Locked(AutoplayPlan())
        plan.update { plan in
            plan.startReply = StubResponse.data(
                Data(
                    ("{\"id\":\"rs_1\",\"kind\":\"track\",\"title\":\"Test Radio\",\"seedId\":\"tr_1\",\"genre\":null,"
                        + "\"items\":[\((1...5).map { autoItem("tr_s\($0)") }.joined(separator: ","))]}").utf8
                ),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        let harness = try PlaybackHarness(handler: autoplayHandler(plan))
        defer { harness.shutdown() }

        _ = await harness.controller.startStation(.track("tr_1"))
        await poll { harness.engine.loadRecords.count == 1 }
        let countBefore = harness.controller.queue.entries.count
        harness.controller.setAutoplay(true)
        harness.controller.setAutoplay(false)
        #expect(harness.controller.station?.seed == .track("tr_1"))
        #expect(harness.controller.queue.entries.count == countBefore)
    }

    /// A shuffled queue moves into Autoplay with shuffle published as off and
    /// the present song order kept.
    @MainActor
    @Test func shuffledQueueMovesIntoAutoplayWithShuffleOff() async throws {
        let plan = Locked(AutoplayPlan())
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }, handler: autoplayHandler(plan))
        defer { harness.shutdown() }

        harness.controller.play([autoSong("tr_1"), autoSong("tr_2"), autoSong("tr_3")], startingAt: 0, shuffled: true)
        await poll { harness.engine.loadRecords.count == 1 }
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_3", "tr_2"])
        let last = try #require(harness.controller.queue.entries.last)
        harness.controller.jump(to: last.id)
        await poll { harness.engine.loadRecords.count == 2 }
        harness.controller.setAutoplay(true)
        await poll { harness.controller.station != nil }
        let body = try #require(plan.get().startBodies.first)
        let seed = try #require(body["seed"] as? [String: Any])
        #expect(seed["tracks"] as? [String] == ["tr_2", "tr_3", "tr_1"])
        #expect(harness.controller.isShuffled)

        let token = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.ended, token: token)
        await poll { harness.controller.queue.current?.id == "tr_a1" }
        #expect(harness.controller.isShuffled == false)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_3", "tr_2", "tr_a1", "tr_a2", "tr_a3", "tr_a4", "tr_a5"])
        #expect(harness.media.lastState?.isShuffled == false)
    }

    /// An Autoplay failure while waiting ends the queue as before, silently.
    @MainActor
    @Test func failureEndsQueueAsBefore() async throws {
        let plan = Locked(AutoplayPlan())
        let gate = DispatchSemaphore(value: 0)
        plan.update { plan in
            plan.startReply = autoplayProblem(422, "radio-empty")
            plan.gate = gate
        }
        let harness = try PlaybackHarness(handler: autoplayHandler(plan))
        defer { harness.shutdown() }
        defer { gate.signal() }

        harness.controller.play([autoSong("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        harness.controller.setAutoplay(true)
        await poll { plan.get().startBodies.count == 1 }
        #expect(harness.controller.phase == .playing)
        harness.engine.emit(.ended, token: token)
        await poll { harness.controller.phase == .findingSongs }
        gate.signal()

        await poll { harness.controller.phase == .idle }
        #expect(harness.controller.station == nil)
        #expect(harness.controller.stationProblem == nil)
        #expect(plan.get().startBodies.count == 1)
    }
}

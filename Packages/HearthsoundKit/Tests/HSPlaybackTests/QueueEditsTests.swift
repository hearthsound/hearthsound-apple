// SPDX-License-Identifier: MPL-2.0
// QueueEditsTests: Play Next, Play Last, removing, moving, clearing and jumping in the queue.
import Foundation
import HSEvents
import HSModel
import HSPlayback
import HSTestSupport
import Testing

/// A song for the queue tests.
private func queueSong(_ id: String, title: String? = nil, duration: TimeInterval = 120) -> Song {
    Song(id: id, title: title ?? "Song \(id)", artists: [], duration: duration, availability: .local)
}

/// A handler serving a stored flac for every song.
private func queueHandler() -> @Sendable (StubRequest) -> StubResponse {
    { request in
        if request.path.hasSuffix("/rest/getSong") {
            let id = requestID(request) ?? ""
            return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
        }
        if request.path.hasSuffix("/rest/stream") {
            return audioResponse()
        }
        return envelope("")
    }
}

/// Counts the lookups of one song through the stub server.
///
/// - Parameters:
///   - harness: The running harness.
///   - id: The song's client id.
/// - Returns: How many `getSong` requests asked for the id.
@MainActor
private func lookupCount(_ harness: PlaybackHarness, of id: String) -> Int {
    harness.server.requests.filter { request in
        request.path.hasSuffix("/rest/getSong") && requestID(request) == id
    }.count
}

/// A `getSong` answer that arrives after a pause, with a stored flac or without a file.
///
/// - Parameters:
///   - id: The song's client id.
///   - stored: Whether the answer reports a stored file.
/// - Returns: The delayed stub answer.
private func slowSongResponse(id: String, stored: Bool) -> StubResponse {
    let file = stored
        ? "\"contentType\":\"audio/flac\",\"suffix\":\"flac\",\"size\":12345,\"hearthsound\":{\"availability\":\"local\",\"inLibrary\":true,\"quality\":{\"format\":\"flac\",\"bitrateKbps\":900,\"sampleRate\":44100,\"bitDepth\":16,\"lossless\":true}}"
        : "\"contentType\":\"\",\"suffix\":\"\",\"size\":0,\"hearthsound\":{\"availability\":\"remote\",\"inLibrary\":false}"
    let body = """
    {"subsonic-response":{"status":"ok","song":{"id":"\(id)","title":"Song","duration":120,\(file)}}}
    """
    return StubResponse(
        status: 200,
        headers: ["Content-Type": "application/json"],
        body: .chunks([.init(Data(body.utf8), delay: .milliseconds(300))])
    )
}

/// The queue editing operations: Play Next, Play Last, remove, move, clear and jump.
@Suite("Queue edits")
struct QueueEditsTests {
    /// Play Next inserts right after the current entry, keeps the current song and the entry's identity,
    /// and skips the current one when asked to.
    @MainActor
    @Test func playNextInsertsAfterCurrent() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("tr_1"), queueSong("tr_2"), queueSong("tr_3")]
        harness.controller.play(songs, startingAt: 1)
        await poll { harness.engine.loadRecords.count == 1 }
        let currentID = try #require(harness.controller.queue.currentEntry).id

        harness.controller.playNext([queueSong("tr_4"), queueSong("tr_5")])
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_2", "tr_4", "tr_5", "tr_3"])
        #expect(harness.controller.queue.currentIndex == 1)
        #expect(harness.controller.queue.currentEntry?.id == currentID)
        #expect(harness.engine.loadRecords.count == 1)

        // A song already in the queue can appear a second time, under a new id.
        harness.controller.playNext([queueSong("tr_1")])
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_2", "tr_1", "tr_4", "tr_5", "tr_3"])
        let ids = harness.controller.queue.entries.map(\.id)
        #expect(Set(ids).count == ids.count)
    }

    /// Play Next with shuffle on inserts after the current entry in both orders, so turning shuffle off
    /// keeps the inserted song right after the current one.
    @MainActor
    @Test func playNextWithShuffleInsertsInBothOrders() async throws {
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }, handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("a"), queueSong("b"), queueSong("c")]
        harness.controller.play(songs, startingAt: 0, shuffled: true)
        await poll { harness.engine.loadRecords.count == 1 }
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "c", "b"])

        harness.controller.playNext([queueSong("d")])
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "d", "c", "b"])

        harness.controller.setShuffle(false)
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "d", "b", "c"])
        #expect(harness.controller.queue.currentIndex == 0)
    }

    /// Play Last appends to the end of both orders.
    @MainActor
    @Test func playLastAppendsToBothOrders() async throws {
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }, handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("a"), queueSong("b"), queueSong("c")]
        harness.controller.play(songs, startingAt: 0, shuffled: true)
        await poll { harness.engine.loadRecords.count == 1 }

        harness.controller.playLast([queueSong("d"), queueSong("e")])
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "c", "b", "d", "e"])
        #expect(harness.controller.queue.currentIndex == 0)

        harness.controller.setShuffle(false)
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "b", "c", "d", "e"])
    }

    /// Starting an empty queue with Play Next or Play Last plays the songs.
    @MainActor
    @Test func addingToAnEmptyQueueStartsIt() async throws {
        let next = try PlaybackHarness(handler: queueHandler())
        defer { next.shutdown() }
        next.controller.playNext([queueSong("a"), queueSong("b")])
        #expect(next.controller.queue.songs.map(\.id) == ["a", "b"])
        #expect(next.controller.queue.currentIndex == 0)
        await poll { next.controller.phase != .idle }

        let last = try PlaybackHarness(handler: queueHandler())
        defer { last.shutdown() }
        last.controller.playLast([queueSong("c")])
        #expect(last.controller.queue.songs.map(\.id) == ["c"])
        #expect(last.controller.queue.currentIndex == 0)
        await poll { last.controller.phase != .idle }
    }

    /// Remove drops only upcoming entries: the current one, played ones and unknown ids stay.
    @MainActor
    @Test func removeUpcomingOnlyRemovesAfterCurrent() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("a"), queueSong("b"), queueSong("c"), queueSong("d"), queueSong("c")]
        harness.controller.play(songs, startingAt: 1)
        await poll { harness.engine.loadRecords.count == 1 }
        let entries = harness.controller.queue.entries
        let currentID = entries[1].id
        let playedID = entries[0].id
        let firstC = entries[2].id
        let secondC = entries[4].id

        harness.controller.removeUpcoming([currentID, playedID, secondC, 999_999])
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "b", "c", "d"])
        #expect(harness.controller.queue.currentIndex == 1)
        #expect(harness.controller.queue.currentEntry?.id == currentID)

        harness.controller.removeUpcoming([firstC])
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "b", "d"])
        #expect(harness.controller.queue.currentIndex == 1)

        // Removing every upcoming entry keeps the current song playing.
        harness.controller.removeUpcoming([entries[3].id])
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "b"])
        #expect(harness.controller.queue.currentIndex == 1)
        #expect(harness.engine.loadRecords.count == 1)
    }

    /// Remove with shuffle on takes the entry out of the remembered order as well.
    @MainActor
    @Test func removeUpcomingWithShuffleUpdatesBothOrders() async throws {
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }, handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("a"), queueSong("b"), queueSong("c"), queueSong("d")]
        harness.controller.play(songs, startingAt: 0, shuffled: true)
        await poll { harness.engine.loadRecords.count == 1 }
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "d", "c", "b"])

        // Remove c, which is upcoming in the shuffled order.
        let cID = try #require(harness.controller.queue.entries.first { $0.song.id == "c" }).id
        harness.controller.removeUpcoming([cID])
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "d", "b"])

        harness.controller.setShuffle(false)
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "b", "d"])
        #expect(harness.controller.queue.currentIndex == 0)
    }

    /// Move reorders upcoming entries only, and ignores a destination that is not upcoming or is being moved.
    @MainActor
    @Test func moveUpcomingReordersOnlyUpcoming() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let songs = ["a", "b", "c", "d", "e"].map { queueSong($0) }
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let id = { (song: String) in
            harness.controller.queue.entries.first { $0.song.id == song }?.id ?? -1
        }

        // Move e before b.
        harness.controller.moveUpcoming([id("e")], before: id("b"))
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "e", "b", "c", "d"])

        // Move b to the end.
        harness.controller.moveUpcoming([id("b")], before: nil)
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "e", "c", "d", "b"])

        // The current entry cannot be moved, and nothing can go before it.
        harness.controller.moveUpcoming([id("a")], before: id("c"))
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "e", "c", "d", "b"])
        harness.controller.moveUpcoming([id("d")], before: id("a"))
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "e", "c", "d", "b"])

        // A destination among the moved entries does nothing.
        harness.controller.moveUpcoming([id("c"), id("d")], before: id("d"))
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "e", "c", "d", "b"])

        // Moving a group keeps the group's order.
        harness.controller.moveUpcoming([id("b"), id("e")], before: id("d"))
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "c", "e", "b", "d"])
        #expect(harness.controller.queue.currentIndex == 0)
        #expect(harness.engine.loadRecords.count == 1)
    }

    /// Move with shuffle on mirrors the new neighbours into the remembered order.
    @MainActor
    @Test func moveUpcomingMirrorsIntoUnshuffledOrder() async throws {
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }, handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("a"), queueSong("b"), queueSong("c"), queueSong("d")]
        harness.controller.play(songs, startingAt: 0, shuffled: true)
        await poll { harness.engine.loadRecords.count == 1 }
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "d", "c", "b"])
        let id = { (song: String) in
            harness.controller.queue.entries.first { $0.song.id == song }?.id
        }

        // A move that changes nothing leaves the remembered order alone.
        harness.controller.moveUpcoming([try #require(id("d"))], before: try #require(id("c")))
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "d", "c", "b"])
        harness.controller.setShuffle(false)
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "b", "c", "d"])

        // Move c before d while shuffled: c lands after the current entry a in the remembered order.
        harness.controller.setShuffle(true)
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "d", "c", "b"])
        harness.controller.moveUpcoming([try #require(id("c"))], before: try #require(id("d")))
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "c", "d", "b"])
        harness.controller.setShuffle(false)
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "c", "b", "d"])
        #expect(harness.controller.queue.currentIndex == 0)

        // Back in shuffle the remembered order is shuffled around a again; moving d before c keeps
        // its new neighbour in the remembered order.
        harness.controller.setShuffle(true)
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "d", "b", "c"])
        harness.controller.moveUpcoming([try #require(id("c"))], before: try #require(id("d")))
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "c", "d", "b"])
        harness.controller.setShuffle(false)
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "c", "b", "d"])
    }

    /// Clear removes everything after the current entry, in both orders, and the current song keeps playing.
    @MainActor
    @Test func clearUpcomingKeepsTheCurrentSong() async throws {
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }, handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("a"), queueSong("b"), queueSong("c"), queueSong("d")]
        harness.controller.play(songs, startingAt: 1, shuffled: true)
        await poll { harness.engine.loadRecords.count == 1 }
        #expect(harness.controller.queue.songs.map(\.id) == ["b", "d", "c", "a"])
        #expect(harness.controller.queue.currentIndex == 0)

        harness.controller.clearUpcoming()
        #expect(harness.controller.queue.songs.map(\.id) == ["b"])
        #expect(harness.controller.queue.currentIndex == 0)
        #expect(harness.engine.loadRecords.count == 1)

        // Clearing again does nothing.
        harness.controller.clearUpcoming()
        #expect(harness.controller.queue.songs.map(\.id) == ["b"])

        // Turning shuffle off keeps only the current song: no earlier songs come back.
        harness.controller.setShuffle(false)
        #expect(harness.controller.queue.songs.map(\.id) == ["b"])
        #expect(harness.controller.queue.currentIndex == 0)
    }

    /// Jump makes the entry current and starts it at once; unknown ids do nothing.
    @MainActor
    @Test func jumpStartsTheEntry() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("a"), queueSong("b"), queueSong("c")]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }

        let cID = try #require(harness.controller.queue.entries.last).id
        harness.controller.jump(to: cID)
        #expect(harness.controller.queue.currentIndex == 2)
        #expect(harness.controller.queue.current?.id == "c")
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(harness.media.lastState?.song.id == "c")

        harness.controller.jump(to: 999_999)
        #expect(harness.controller.queue.currentIndex == 2)
        #expect(harness.engine.loadRecords.count == 2)
    }

    /// A change reaches both the shuffled queue and the remembered order, so it survives turning shuffle off.
    @MainActor
    @Test func changeAndAvailabilityReachTheRememberedOrder() async throws {
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }, handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("a"), queueSong("b"), queueSong("c")]
        harness.controller.play(songs, startingAt: 0, shuffled: true)
        await poll { harness.engine.loadRecords.count == 1 }
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "c", "b"])

        harness.controller.apply(EntityChange(id: "b", feedback: Feedback(isLiked: true), inLibrary: nil))
        harness.controller.apply(.trackAvailability(songID: "b", availability: .remote))
        #expect(harness.controller.queue.songs.first { $0.id == "b" }?.feedback.isLiked == true)
        #expect(harness.controller.queue.songs.first { $0.id == "b" }?.availability == .remote)

        harness.controller.setShuffle(false)
        #expect(harness.controller.queue.songs.map(\.id) == ["a", "b", "c"])
        #expect(harness.controller.queue.songs.first { $0.id == "b" }?.feedback.isLiked == true)
        #expect(harness.controller.queue.songs.first { $0.id == "b" }?.availability == .remote)
    }

    /// A prepared next song stays prepared when it still follows, and is withdrawn and prepared again
    /// when another entry moves in front of it.
    @MainActor
    @Test func movingThePreparedSongWithdrawsAndPreparesAgain() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("tr_1"), queueSong("tr_2", duration: 100), queueSong("tr_3", duration: 90)]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.duration(120), token: load.item.token)
        await poll { harness.controller.duration == 120 }
        harness.engine.emit(.position(100, received: nil), token: load.item.token)
        await poll { lookupCount(harness, of: "tr_2") == 1 }
        await poll { harness.engine.nextCalls.last.flatMap { $0 } != nil }

        let id = { (song: String) in
            harness.controller.queue.entries.first { $0.song.id == song }?.id ?? -1
        }

        // Moving tr_3 in front of the prepared tr_2 withdraws it and prepares tr_3 instead.
        let callsBefore = harness.engine.nextCalls.count
        harness.controller.moveUpcoming([id("tr_3")], before: id("tr_2"))
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_3", "tr_2"])
        await poll { lookupCount(harness, of: "tr_3") == 1 }
        await poll { harness.engine.nextCalls.count >= callsBefore + 2 }
        #expect(harness.engine.nextCalls[callsBefore] == nil)
        #expect(harness.engine.nextCalls.last.flatMap { $0 } != nil)

        // Moving tr_2 back in front prepares it again.
        harness.controller.moveUpcoming([id("tr_2")], before: id("tr_3"))
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_2", "tr_3"])
        await poll { lookupCount(harness, of: "tr_2") == 2 }
        await poll { harness.engine.nextCalls.last.flatMap { $0 } != nil }
        #expect(harness.engine.nextCalls.last.flatMap { $0 } != nil)

        // An edit that leaves the next song in place keeps the prepared item.
        let callsAfter = harness.engine.nextCalls.count
        harness.controller.playLast([queueSong("tr_4")])
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_2", "tr_3", "tr_4"])
        try? await Task.sleep(for: .milliseconds(60))
        #expect(harness.engine.nextCalls.count == callsAfter)
    }

    /// A slow pick lookup that lands after a jump does not replace the jumped-to song.
    @MainActor
    @Test func jumpDuringSlowPickWins() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                return id == "tr_2" ? slowSongResponse(id: id, stored: true) : songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let songs = [queueSong("tr_1"), queueSong("tr_2"), queueSong("tr_3")]
        harness.controller.play([songs[0], songs[2]], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }

        // The car picks a new queue at tr_2; the lookup is slow.
        let pickTask = Task {
            await harness.controller.pick([queueSong("tr_2"), queueSong("tr_3")], startingAt: 0, shuffled: false, source: nil)
        }
        await poll {
            harness.server.requests.contains { $0.path.hasSuffix("/rest/getSong") && requestID($0) == "tr_2" }
        }
        let cID = try #require(harness.controller.queue.entries.last).id
        harness.controller.jump(to: cID)
        let outcome = await pickTask.value
        #expect(outcome == .replaced)
        #expect(harness.controller.queue.current?.id == "tr_3")
        try? await Task.sleep(for: .milliseconds(500))
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_3"])
        #expect(harness.controller.queue.current?.id == "tr_3")
        #expect(harness.engine.loadRecords.count == 2)
    }

    /// Jumping to the song a waiting pick is fetching does not abandon its download.
    @MainActor
    @Test func jumpToFetchedSongKeepsItsAcquisition() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_2" {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_2","targetId":"tr_2","state":"downloading","percent":10,"progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let songs = [queueSong("tr_1"), queueSong("tr_2")]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }

        // The car taps the remote song in the queue: the server starts fetching it.
        let outcome = await harness.controller.pick(queueIndex: 1)
        #expect(outcome == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_2"
            }
            return false
        }
        let id2 = try #require(harness.controller.queue.entries.last).id

        // The listener taps the same song in the phone's queue.
        harness.controller.jump(to: id2)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(harness.controller.pendingPick == nil)
        #expect(!harness.server.requests.contains { $0.path.hasSuffix("/rest/hsAbandonAcquisition") })
        #expect(harness.controller.queue.current?.id == "tr_2")
    }

    /// A pick of an entry removed while its lookup runs starts nothing.
    @MainActor
    @Test func removedEntryDuringPickLookupStartsNothing() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_2" {
                    return slowSongResponse(id: id, stored: false)
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_2","targetId":"tr_2","state":"searching"}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let songs = [queueSong("tr_1"), queueSong("tr_2"), queueSong("tr_3")]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        let id2 = harness.controller.queue.entries[1].id

        let pickTask = Task { await harness.controller.pick(queueIndex: 1) }
        await poll {
            harness.server.requests.contains { $0.path.hasSuffix("/rest/getSong") && requestID($0) == "tr_2" }
        }
        harness.controller.removeUpcoming([id2])
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_3"])
        let outcome = await pickTask.value
        #expect(outcome == .replaced)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(harness.controller.pendingPick == nil)
        #expect(!harness.server.requests.contains { $0.path.hasSuffix("/rest/hsAcquire") })
    }
}

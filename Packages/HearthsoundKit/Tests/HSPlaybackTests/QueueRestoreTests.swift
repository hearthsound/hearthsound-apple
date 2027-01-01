// SPDX-License-Identifier: MPL-2.0
// QueueRestoreTests: restoring the queue from the phone and from the server, resuming, and saving it back.
import Foundation
import HSEvents
import HSNativeAPI
import HSModel
import HSPlayback
import HSRestAPI
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// One song for a stored queue.
private func queueSong(_ id: String, duration: Int = 120, availability: Availability = .local) -> Song {
    Song(id: id, title: id, artists: [], duration: TimeInterval(duration), availability: availability)
}

/// One entry of a saved-queue answer, as the server sends it.
private func savedEntry(_ id: String, title: String, duration: Int = 30) -> String {
    """
    {"id":"\(id)","title":"\(title)","contentType":"audio/flac","suffix":"flac","size":12345,"duration":\(duration),"hearthsound":{"availability":"local","inLibrary":true}}
    """
}

/// Builds a controller over the harness's store, with its own engine, so the restore in its init sees what was saved.
///
/// - Parameter harness: The test harness whose library and server it shares.
/// - Returns: The controller and the engine it loads into.
@MainActor
private func restoredController(_ harness: PlaybackHarness) -> (PlaybackController, FakeEngine) {
    let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
    let engine = FakeEngine()
    let controller = PlaybackController(
        engine: engine,
        session: FakeSession(),
        media: FakeMediaPublisher(),
        rest: RestClient(connection: connection, http: harness.client),
        native: NativeAPI(connection: connection, http: harness.client),
        canAcquire: true,
        mediaDirectory: MediaDirectory(accountID: "restored", cachesDirectory: harness.directory),
        library: harness.library,
        songFiles: harness.songFiles,
        http: harness.client,
        clock: harness.clock
    )
    return (controller, engine)
}

/// A stub handler answering stored songs, raw streams and saved-queue calls.
private func queueHandler(queueBody: String? = nil) -> @Sendable (StubRequest) -> StubResponse {
    { request in
        if request.path.hasSuffix("/rest/getSong") {
            return songResponse(id: requestID(request) ?? "", contentType: "audio/flac", suffix: "flac", duration: 120)
        }
        if request.path.hasSuffix("/rest/stream") {
            return audioResponse()
        }
        if request.path.hasSuffix("/rest/getPlayQueueByIndex") {
            if let queueBody {
                return StubResponse.data(Data(queueBody.utf8), status: 200, headers: ["Content-Type": "application/json"])
            }
            return envelope("")
        }
        if request.path.hasSuffix("/rest/savePlayQueueByIndex") {
            return envelope("")
        }
        return envelope("")
    }
}

/// The `savePlayQueueByIndex` requests the stub server received.
@MainActor
private func saves(_ harness: PlaybackHarness) -> [StubRequest] {
    harness.server.requests.filter { $0.path.hasSuffix("/rest/savePlayQueueByIndex") }
}

/// The value of one form field of a save request.
private func field(_ request: StubRequest, _ name: String) -> String? {
    request.formValues.first { $0.name == name }?.value
}

@Suite("Queue Restore")
struct QueueRestoreTests {
    /// A saved queue restores paused at its position without a request, and Play resumes there.
    @MainActor
    @Test func restorePlaysAtTheSavedPositionWithoutARequest() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let song = queueSong("tr_1")
        await harness.library.setSetting(
            StoredQueue(songs: [song], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_1", seconds: 42),
            key: QueueKeeper.positionKey
        )
        let (controller, engine) = restoredController(harness)
        #expect(controller.phase == .idle)
        #expect(controller.queue.songs.map(\.id) == ["tr_1"])
        #expect(controller.queue.current?.id == "tr_1")
        #expect(controller.position == 42)
        #expect(controller.duration == 120)
        #expect(!controller.isShuffled)
        #expect(engine.loadRecords.isEmpty)
        #expect(harness.server.requests.isEmpty, "a restored queue asked the server")
        #expect(harness.media.states.isEmpty, "a restored queue was published to Now Playing")
        #expect(harness.session.activateCount == 0, "a restored queue took the audio session")

        controller.play()
        await poll { engine.loadRecords.count == 1 }
        let load = try #require(engine.loadRecords.first)
        #expect(load.position == 42)
        #expect(load.item.timeBase == 0)
        #expect(load.item.contentType == "audio/flac")
        #expect(controller.position == 42)
    }

    /// A restored shuffled queue keeps its order and turns back into the order shuffle replaced; the position follows the song.
    @MainActor
    @Test func restoreKeepsShuffleAndTheUnshuffledOrder() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("tr_a"), queueSong("tr_b"), queueSong("tr_c")]
        await harness.library.setSetting(
            StoredQueue(songs: songs, unshuffled: [2, 0, 1], currentIndex: 1),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 1, songID: "tr_b", seconds: 30),
            key: QueueKeeper.positionKey
        )
        let (controller, _) = restoredController(harness)
        #expect(controller.isShuffled)
        #expect(controller.queue.songs.map(\.id) == ["tr_a", "tr_b", "tr_c"])
        #expect(controller.queue.currentIndex == 1)
        #expect(controller.position == 30)

        controller.setShuffle(false)
        #expect(!controller.isShuffled)
        #expect(controller.queue.songs.map(\.id) == ["tr_c", "tr_a", "tr_b"])
        #expect(controller.queue.current?.id == "tr_b")
        #expect(controller.queue.currentIndex == 2)
    }

    /// The same song twice in a restored queue resumes the copy at the saved place.
    @MainActor
    @Test func restoreWithTheSameSongTwice() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let song = queueSong("tr_1")
        await harness.library.setSetting(
            StoredQueue(songs: [song, song], unshuffled: nil, currentIndex: 1),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 1, songID: "tr_1", seconds: 15),
            key: QueueKeeper.positionKey
        )
        let (controller, engine) = restoredController(harness)
        #expect(controller.queue.entries.count == 2)
        #expect(controller.queue.currentIndex == 1)
        #expect(controller.queue.entries[0].id != controller.queue.entries[1].id)
        #expect(controller.position == 15)
        controller.play()
        await poll { engine.loadRecords.count == 1 }
        let load = try #require(engine.loadRecords.first)
        #expect(load.position == 15)
    }

    /// An unreadable queue, an index out of range or a position past the end restore safely.
    @MainActor
    @Test func corruptQueueAndOutOfRangeIndexAreIgnored() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        await harness.library.setSetting("not a queue", key: QueueKeeper.queueKey)
        let (first, _) = restoredController(harness)
        #expect(first.queue.isEmpty)
        #expect(first.phase == .idle)
        #expect(first.position == 0)

        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_1")], unshuffled: nil, currentIndex: 4),
            key: QueueKeeper.queueKey
        )
        let (second, _) = restoredController(harness)
        #expect(second.queue.isEmpty)

        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_1", duration: 30)], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_1", seconds: 900),
            key: QueueKeeper.positionKey
        )
        let (third, engine) = restoredController(harness)
        #expect(third.position == 0, "a position past the end must start the song again")
        await poll { QueueKeeper.storedPosition(in: harness.library)?.seconds == 0 }
        third.play()
        await poll { engine.loadRecords.count == 1 }
        #expect(engine.loadRecords.first?.position == 0)

        // A position saved for another song in the same place is ignored.
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_other", seconds: 20),
            key: QueueKeeper.positionKey
        )
        let (fourth, _) = restoredController(harness)
        #expect(fourth.position == 0)
    }

    /// A song that needs a transcode resumes at the saved position.
    @MainActor
    @Test func transcodeResumesAtTheSavedPosition() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: requestID(request) ?? "", contentType: "audio/wavpack", suffix: "wv", duration: 120)
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_1")], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_1", seconds: 20.5),
            key: QueueKeeper.positionKey
        )
        let (controller, engine) = restoredController(harness)
        controller.play()
        await poll { engine.loadRecords.count == 1 }
        let load = try #require(engine.loadRecords.first)
        #expect(load.item.contentType == "audio/ogg")
        #expect(load.item.timeBase == 20.5)
        #expect(load.position == 0)
        #expect(controller.position == 20.5)
    }

    /// A lookup that fails once keeps the resume position for the retry, and Try Again resumes there as well.
    @MainActor
    @Test func resumeSurvivesAFailedLookupAndTryAgain() async throws {
        let attempts = Locked(0)
        let succeed = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let count = attempts.get()
                attempts.set(count + 1)
                if succeed.get() || count >= 1 {
                    return songResponse(id: requestID(request) ?? "", contentType: "audio/flac", suffix: "flac", duration: 120)
                }
                return StubResponse(status: 503)
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_1")], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_1", seconds: 15),
            key: QueueKeeper.positionKey
        )
        let (controller, engine) = restoredController(harness)
        controller.play()
        await poll { attempts.get() == 1 }
        await poll { controller.phase == .recovering }
        await waitForDeadline(harness.clock, after: 0.5)
        harness.clock.advance(by: .seconds(0.51))
        await poll { engine.loadRecords.count == 1 }
        let load = try #require(engine.loadRecords.first)
        #expect(load.position == 15)

        // Try Again with the server down, then back.
        attempts.set(0)
        succeed.set(false)
        let harness2 = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let count = attempts.get()
                attempts.set(count + 1)
                if succeed.get() {
                    return songResponse(id: requestID(request) ?? "", contentType: "audio/flac", suffix: "flac", duration: 120)
                }
                return StubResponse(status: 503)
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness2.shutdown() }
        await harness2.library.setSetting(
            StoredQueue(songs: [queueSong("tr_1")], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness2.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_1", seconds: 25),
            key: QueueKeeper.positionKey
        )
        let (second, secondEngine) = restoredController(harness2)
        second.play()
        await poll { second.phase == .recovering }
        await waitForDeadline(harness2.clock, after: 0.5)
        harness2.clock.advance(by: .seconds(0.51))
        await poll { attempts.get() >= 2 }
        await poll { second.phase == .recovering }
        await waitForDeadline(harness2.clock, after: 2.0)
        harness2.clock.advance(by: .seconds(2.01))
        await poll {
            if case .failed = second.phase { return true }
            return false
        }
        succeed.set(true)
        second.retry()
        await poll { secondEngine.loadRecords.count == 1 }
        #expect(secondEngine.loadRecords.first?.position == 25)
    }

    /// A phone with no queue takes the one the server saved, paused at its position, and keeps it on the phone.
    @MainActor
    @Test func serverQueueRestoresWhenThePhoneHasNone() async throws {
        let body = "{\"subsonic-response\":{\"status\":\"ok\",\"playQueueByIndex\":{\"currentIndex\":1,\"position\":42500,\"changedBy\":\"other\",\"entry\":[\(savedEntry("tr_1", title: "One")),\(savedEntry("tr_2", title: "Two", duration: 100))]}}}"
        let harness = try PlaybackHarness(handler: queueHandler(queueBody: body))
        defer { harness.shutdown() }
        let (controller, engine) = restoredController(harness)
        #expect(controller.queue.isEmpty)
        await controller.restoreFromServer()
        #expect(controller.queue.songs.map(\.id) == ["tr_1", "tr_2"])
        #expect(controller.queue.current?.id == "tr_2")
        #expect(controller.queue.currentIndex == 1)
        #expect(controller.position == 42.5)
        #expect(controller.duration == 100)
        #expect(controller.phase == .idle)
        #expect(engine.loadRecords.isEmpty)
        let reads = harness.server.requests.filter { $0.path.hasSuffix("/rest/getPlayQueueByIndex") }.count
        #expect(reads == 1)

        await controller.restoreFromServer()
        #expect(harness.server.requests.filter { $0.path.hasSuffix("/rest/getPlayQueueByIndex") }.count == 1)

        // The server's queue is now the phone's own: it restores from the phone, without asking the server.
        await poll { QueueKeeper.storedQueue(in: harness.library)?.songs.map(\.id) == ["tr_1", "tr_2"] }
        let (local, _) = restoredController(harness)
        #expect(local.queue.songs.map(\.id) == ["tr_1", "tr_2"])
        #expect(local.queue.current?.id == "tr_2")
        #expect(local.position == 42.5)
        // Leaving the app without a change sends nothing, so the server keeps whichever device wrote last.
        let before = saves(harness).count
        controller.flushSavedQueue()
        local.flushSavedQueue()
        harness.clock.advance(by: .seconds(3))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(saves(harness).count == before, "an unchanged queue was sent")

        controller.play()
        await poll { engine.loadRecords.count == 1 }
        #expect(engine.loadRecords.first?.position == 42.5)
    }

    /// A queue saved on the phone wins over the server's, and the server is not asked.
    @MainActor
    @Test func localQueueWinsOverTheServer() async throws {
        let body = "{\"subsonic-response\":{\"status\":\"ok\",\"playQueueByIndex\":{\"currentIndex\":0,\"position\":1000,\"entry\":[\(savedEntry("tr_server", title: "Server"))]}}}"
        let harness = try PlaybackHarness(handler: queueHandler(queueBody: body))
        defer { harness.shutdown() }
        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_local")], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        let (controller, _) = restoredController(harness)
        await controller.restoreFromServer()
        #expect(controller.queue.songs.map(\.id) == ["tr_local"])
        #expect(!harness.server.requests.contains { $0.path.hasSuffix("/rest/getPlayQueueByIndex") })
    }

    /// A queue started while the server's queue is still being read is kept; the server's is dropped.
    @MainActor
    @Test func serverQueueIsIgnoredWhenAQueueStartsWhileReading() async throws {
        let body = "{\"subsonic-response\":{\"status\":\"ok\",\"playQueueByIndex\":{\"currentIndex\":0,\"position\":1000,\"entry\":[\(savedEntry("tr_server", title: "Server"))]}}}"
        let gate = DispatchSemaphore(value: 0)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getPlayQueueByIndex") {
                gate.wait()
                return StubResponse.data(Data(body.utf8), status: 200, headers: ["Content-Type": "application/json"])
            }
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: requestID(request) ?? "", contentType: "audio/flac", suffix: "flac", duration: 120)
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer {
            gate.signal()
            harness.shutdown()
        }
        let controller = harness.controller
        let read = Task { await controller.restoreFromServer() }
        await poll { harness.server.requests.contains { $0.path.hasSuffix("/rest/getPlayQueueByIndex") } }
        controller.play([queueSong("tr_played")], startingAt: 0)
        gate.signal()
        await read.value
        #expect(controller.queue.songs.map(\.id) == ["tr_played"])
        #expect(controller.phase == .resolving || controller.phase == .playing)
    }

    /// With shuffle on, the server's queue arrives in the order it came in.
    @MainActor
    @Test func serverQueueWithShuffleOnKeepsTheOrderItCameIn() async throws {
        let body = "{\"subsonic-response\":{\"status\":\"ok\",\"playQueueByIndex\":{\"currentIndex\":0,\"position\":0,\"entry\":[\(savedEntry("tr_a", title: "A")),\(savedEntry("tr_b", title: "B")),\(savedEntry("tr_c", title: "C"))]}}}"
        let harness = try PlaybackHarness(handler: queueHandler(queueBody: body))
        defer { harness.shutdown() }
        await harness.library.setPlayerSettings(PlayerSettings(isShuffled: true, repeatMode: .off))
        let (controller, _) = restoredController(harness)
        #expect(controller.isShuffled)
        await controller.restoreFromServer()
        #expect(controller.isShuffled)
        #expect(controller.queue.songs.map(\.id) == ["tr_a", "tr_b", "tr_c"])
        controller.setShuffle(false)
        #expect(controller.queue.songs.map(\.id) == ["tr_a", "tr_b", "tr_c"])
    }

    /// A queue change reaches the server after two seconds with the position in milliseconds; position ticks do not.
    @MainActor
    @Test func queueChangeIsSentAfterTwoSecondsAndPositionEveryFifth() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let controller = harness.controller
        controller.play([queueSong("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { controller.phase == .playing }
        await poll { QueueKeeper.storedQueue(in: harness.library)?.songs.map(\.id) == ["tr_1"] }

        harness.clock.advance(by: .seconds(1))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(saves(harness).isEmpty, "the queue reached the server before two seconds")
        harness.clock.advance(by: .seconds(1.5))
        await poll { saves(harness).count == 1 }
        let first = try #require(saves(harness).first)
        #expect(first.formValues.filter { $0.name == "id" }.map(\.value) == ["tr_1"])
        #expect(field(first, "currentIndex") == "0")
        #expect(field(first, "position") == "0")

        harness.engine.emit(.position(3, received: nil), token: load.item.token)
        await poll { controller.position == 3 }
        try? await Task.sleep(for: .milliseconds(40))
        #expect(QueueKeeper.storedPosition(in: harness.library)?.seconds == 0, "the position was written before five seconds")
        harness.engine.emit(.position(6, received: nil), token: load.item.token)
        await poll { QueueKeeper.storedPosition(in: harness.library)?.seconds == 6 }
        #expect(saves(harness).count == 1, "a position tick sent the queue")

        harness.engine.emit(.position(9, received: nil), token: load.item.token)
        await poll { controller.position == 9 }
        controller.flushSavedQueue()
        await poll { saves(harness).count == 2 }
        let second = try #require(saves(harness).last)
        #expect(field(second, "position") == "9000")
        await poll { QueueKeeper.storedPosition(in: harness.library)?.seconds == 9 }
    }

    /// A seek writes the position, and a pause writes the position and sends the queue.
    @MainActor
    @Test func pauseAndSeekSaveThePosition() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let controller = harness.controller
        controller.play([queueSong("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { controller.phase == .playing }

        controller.seek(to: 30)
        await poll { controller.position == 30 }
        await poll { QueueKeeper.storedPosition(in: harness.library)?.seconds == 30 }

        // Under five seconds nothing is written; the pause writes the exact position, without the five-second step.
        harness.engine.emit(.position(34, received: nil), token: load.item.token)
        await poll { controller.position == 34 }
        try? await Task.sleep(for: .milliseconds(40))
        #expect(QueueKeeper.storedPosition(in: harness.library)?.seconds == 30)
        controller.pause()
        await poll { controller.phase == .paused }
        harness.engine.emit(.paused, token: load.item.token)
        await poll { QueueKeeper.storedPosition(in: harness.library)?.seconds == 34 }
        harness.clock.advance(by: .seconds(2.5))
        await poll {
            saves(harness).contains { field($0, "position") == "34000" }
        }
    }

    /// Signing out stops the keeper first: nothing empty is saved and no send follows.
    @MainActor
    @Test func shutdownSavesNothing() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let controller = harness.controller
        controller.play([queueSong("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { controller.phase == .playing }
        await poll { QueueKeeper.storedQueue(in: harness.library)?.songs.map(\.id) == ["tr_1"] }

        controller.shutdown()
        harness.clock.advance(by: .seconds(3))
        try? await Task.sleep(for: .milliseconds(60))
        #expect(saves(harness).isEmpty, "sign-out sent the queue")
        #expect(QueueKeeper.storedQueue(in: harness.library)?.songs.map(\.id) == ["tr_1"], "sign-out erased the saved queue")
    }

    /// Shuffle and queue edits made after a restore, without playing, keep the restored position and its song.
    @MainActor
    @Test func queueEditsAfterRestoreKeepThePosition() async throws {
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }, handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("tr_a"), queueSong("tr_b"), queueSong("tr_c")]
        await harness.library.setSetting(
            StoredQueue(songs: songs, unshuffled: nil, currentIndex: 1),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 1, songID: "tr_b", seconds: 42),
            key: QueueKeeper.positionKey
        )
        let (controller, _) = restoredController(harness)
        #expect(controller.position == 42)
        controller.setShuffle(true)
        #expect(controller.isShuffled)
        #expect(controller.queue.current?.id == "tr_b")
        #expect(controller.queue.currentIndex == 0)

        await poll {
            let stored = QueueKeeper.storedQueue(in: harness.library)
            let position = QueueKeeper.storedPosition(in: harness.library)
            return stored?.currentIndex == 0 && stored?.songs.first?.id == "tr_b"
                && position?.index == 0 && position?.songID == "tr_b" && position?.seconds == 42
        }
        harness.clock.advance(by: .seconds(2.5))
        await poll {
            saves(harness).contains {
                field($0, "currentIndex") == "0" && field($0, "position") == "42000"
                    && $0.formValues.filter { $0.name == "id" }.map(\.value) == ["tr_b", "tr_c", "tr_a"]
            }
        }
        let (next, _) = restoredController(harness)
        #expect(next.isShuffled)
        #expect(next.queue.current?.id == "tr_b")
        #expect(next.queue.currentIndex == 0)
        #expect(next.position == 42)
    }

    /// A first Play after a restore that fails, as with no network, keeps the restored position on the phone and server.
    @MainActor
    @Test func failedPlayKeepsTheRestoredPosition() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return StubResponse(status: 503)
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_1")], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_1", seconds: 42),
            key: QueueKeeper.positionKey
        )
        let (controller, _) = restoredController(harness)
        controller.play()
        await poll { controller.phase == .recovering }
        #expect(controller.position == 42)
        controller.flushSavedQueue()
        await poll { saves(harness).count == 1 }
        #expect(field(try #require(saves(harness).first), "position") == "42000")
        await poll { QueueKeeper.storedPosition(in: harness.library)?.seconds == 42 }
        let (next, _) = restoredController(harness)
        #expect(next.position == 42)
    }

    /// A queue longer than the stored limit keeps its song and position across a relaunch.
    @MainActor
    @Test func longQueueResumesAtTheSavedPosition() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let songs = (0..<1100).map { queueSong("tr_\($0)") }
        harness.controller.play(songs, startingAt: 900)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(15, received: nil), token: load.item.token)
        await poll { harness.controller.position == 15 }

        await poll { QueueKeeper.storedPosition(in: harness.library)?.seconds == 15 }
        let stored = try #require(QueueKeeper.storedQueue(in: harness.library))
        #expect(stored.songs.count == 1000)
        #expect(stored.currentIndex == 800)
        #expect(stored.songs[stored.currentIndex].id == "tr_900")
        let saved = try #require(QueueKeeper.storedPosition(in: harness.library))
        #expect(saved.index == 800)
        #expect(saved.songID == "tr_900")

        let (next, _) = restoredController(harness)
        #expect(next.queue.entries.count == 1000)
        #expect(next.queue.current?.id == "tr_900")
        #expect(next.position == 15)
    }

    /// Previous restarts a restored song from its beginning.
    @MainActor
    @Test func previousRestartsARestoredSong() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let songs = [queueSong("tr_a"), queueSong("tr_b"), queueSong("tr_c")]
        await harness.library.setSetting(
            StoredQueue(songs: songs, unshuffled: nil, currentIndex: 1),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 1, songID: "tr_b", seconds: 42),
            key: QueueKeeper.positionKey
        )
        let (controller, engine) = restoredController(harness)
        controller.previous()
        await poll { engine.loadRecords.count == 1 }
        let load = try #require(engine.loadRecords.first)
        #expect(load.position == 0)
        #expect(controller.position == 0)
        #expect(controller.queue.current?.id == "tr_b")
    }

    /// Next at the end of the queue clears the restored position, with repeat off and with Repeat All.
    @MainActor
    @Test func nextAtTheEndClearsTheRestoredPosition() async throws {
        // Repeat off: Next stops at the end, and Play starts the song from the beginning.
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_a")], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_a", seconds: 42),
            key: QueueKeeper.positionKey
        )
        let (controller, engine) = restoredController(harness)
        #expect(controller.position == 42)
        controller.next()
        await poll { controller.phase == .idle && controller.position == 0 }
        controller.play()
        await poll { engine.loadRecords.count == 1 }
        let load = try #require(engine.loadRecords.first)
        #expect(load.position == 0)

        // Repeat All: Next wraps to the first song from its beginning.
        let harness2 = try PlaybackHarness(handler: queueHandler())
        defer { harness2.shutdown() }
        await harness2.library.setSetting(
            StoredQueue(songs: [queueSong("tr_a")], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness2.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_a", seconds: 42),
            key: QueueKeeper.positionKey
        )
        let (second, secondEngine) = restoredController(harness2)
        second.setRepeatMode(.all)
        second.next()
        await poll { secondEngine.loadRecords.count == 1 }
        let wrapped = try #require(secondEngine.loadRecords.first)
        #expect(wrapped.position == 0)
        #expect(second.queue.current?.id == "tr_a")
    }

    /// A like made while a restored queue waits survives a relaunch, though nothing was sent to the server.
    @MainActor
    @Test func likeAfterRestoreSurvivesRelaunch() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_1")], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_1", seconds: 42),
            key: QueueKeeper.positionKey
        )
        let (controller, _) = restoredController(harness)
        controller.apply(EntityChange(id: "tr_1", feedback: Feedback(isLiked: true), inLibrary: nil))
        #expect(controller.queue.current?.feedback.isLiked == true)
        await poll { QueueKeeper.storedQueue(in: harness.library)?.songs.first?.feedback.isLiked == true }
        let (next, _) = restoredController(harness)
        #expect(next.queue.current?.feedback.isLiked == true)
        #expect(next.position == 42)
        #expect(saves(harness).isEmpty)
    }

    /// While a restored queue waits, the current song is read again so changes made elsewhere reach it.
    @MainActor
    @Test func idleRefreshReadsTheRestoredSong() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_1")], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_1", seconds: 42),
            key: QueueKeeper.positionKey
        )
        let (controller, engine) = restoredController(harness)
        let reads = Locked<[Song]>([])
        controller.onSongRead = { song in reads.update { $0.append(song) } }
        controller.refreshCurrentSong()
        await poll { reads.get().count == 1 }
        #expect(reads.get().first?.id == "tr_1")
        #expect(engine.loadRecords.isEmpty)
        #expect(harness.server.requests.allSatisfy { $0.path.hasSuffix("/rest/getSong") })
    }

    /// Leaving the app without a change sends nothing, on the phone and on the server.
    @MainActor
    @Test func flushWithoutChangesSendsNothing() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_1")], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_1", seconds: 42),
            key: QueueKeeper.positionKey
        )
        let (controller, _) = restoredController(harness)
        controller.flushSavedQueue()
        harness.clock.advance(by: .seconds(3))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(saves(harness).isEmpty)
        #expect(QueueKeeper.storedPosition(in: harness.library)?.seconds == 42)
    }

    /// A seek made before Play moves where the restored song resumes, and a relaunch keeps it.
    @MainActor
    @Test func seekBeforePlayIsSaved() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_1")], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_1", seconds: 42),
            key: QueueKeeper.positionKey
        )
        let (controller, _) = restoredController(harness)
        controller.seek(to: 90)
        #expect(controller.position == 90)
        await poll { QueueKeeper.storedPosition(in: harness.library)?.seconds == 90 }
        let (next, engine) = restoredController(harness)
        #expect(next.position == 90)
        next.play()
        await poll { engine.loadRecords.count == 1 }
        #expect(engine.loadRecords.first?.position == 90)
    }

    /// A restored song the server no longer holds starts its fetch from the beginning, so the time never jumps back.
    @MainActor
    @Test func fetchingARestoredSongStartsAtTheBeginning() async throws {
        let stored = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                if stored.get() {
                    return songResponse(id: requestID(request) ?? "", contentType: "audio/flac", suffix: "flac", duration: 120)
                }
                return songResponse(id: requestID(request) ?? "", contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([#"{"id":"ac_1","targetId":"tr_cat","state":"searching"}"#])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        await harness.library.setSetting(
            StoredQueue(songs: [queueSong("tr_cat", availability: .remote)], unshuffled: nil, currentIndex: 0),
            key: QueueKeeper.queueKey
        )
        await harness.library.setSetting(
            StoredQueuePosition(index: 0, songID: "tr_cat", seconds: 30),
            key: QueueKeeper.positionKey
        )
        let (controller, engine) = restoredController(harness)
        #expect(controller.position == 30)
        controller.play()
        await poll {
            if case .waiting(let acquisition) = controller.phase {
                return acquisition.id == "ac_1"
            }
            return false
        }
        #expect(controller.position == 0, "the restored position stayed while the song waits to be fetched")
        await poll { QueueKeeper.storedPosition(in: harness.library)?.seconds == 0 }

        stored.set(true)
        controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_1",
            targetID: "tr_cat",
            state: .completed,
            percent: 100
        )))
        await poll { engine.loadRecords.count == 1 }
        let load = try #require(engine.loadRecords.first)
        #expect(load.position == 0)
        #expect(load.item.timeBase == 0)
    }

    /// Closing at second 42 leaves the queue on the phone, and the next controller restores it at 42.
    @MainActor
    @Test func closeKeepsTheQueueAndItsPosition() async throws {
        let harness = try PlaybackHarness(handler: queueHandler())
        defer { harness.shutdown() }
        let controller = harness.controller
        controller.play([queueSong("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { controller.phase == .playing }
        harness.engine.emit(.position(42, received: nil), token: load.item.token)
        await poll { controller.position == 42 }

        await controller.close()
        #expect(controller.phase == .idle)
        #expect(QueueKeeper.storedPosition(in: harness.library)?.seconds == 42)

        let (restored, engine) = restoredController(harness)
        #expect(restored.phase == .idle)
        #expect(restored.queue.songs.map(\.id) == ["tr_1"])
        #expect(restored.position == 42)
        #expect(engine.loadRecords.isEmpty)
    }
}

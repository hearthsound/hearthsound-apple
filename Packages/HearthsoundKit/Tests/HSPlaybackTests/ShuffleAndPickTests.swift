// SPDX-License-Identifier: MPL-2.0
// ShuffleAndPickTests: shuffle and repeat behavior, saved settings, commands and pending picks.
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

/// A form value of a request, when present.
private func form(_ request: StubRequest, _ name: String) -> String? {
    request.formValues.first { $0.name == name }?.value
}

/// A song for tests.
private func song(_ id: String, duration: TimeInterval = 120) -> Song {
    Song(id: id, title: "Song \(id)", artists: [], duration: duration, availability: .local)
}

/// An acquisition row in the searching state.
private func searchingRow(_ acquisitionID: String, targetID: String) -> String {
    "{\"id\":\"\(acquisitionID)\",\"targetId\":\"\(targetID)\",\"state\":\"searching\"}"
}

/// A handler serving stored songs for every id, except the ids `unavailable`.
private func storedHandler(unavailable: Set<String> = []) -> @Sendable (StubRequest) -> StubResponse {
    { request in
        if request.path.hasSuffix("/rest/getSong") {
            let id = requestID(request) ?? ""
            if unavailable.contains(id) {
                return songResponse(id: id, contentType: "", suffix: "")
            }
            return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
        }
        if request.path.hasSuffix("/rest/stream") {
            return audioResponse()
        }
        return envelope("")
    }
}

@Suite("Shuffle and picks")
struct ShuffleAndPickTests {
    /// Checks shuffle on and off with a duplicate song, keeping the same song
    /// playing and without reloading it.
    @MainActor
    @Test func shuffleOnAndOffWithDuplicate() async throws {
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }, handler: storedHandler())
        defer { harness.shutdown() }

        let first = Song(id: "tr_1", title: "First", availability: .local)
        let second = song("tr_2")
        let duplicate = Song(id: "tr_1", title: "First Again", availability: .local)
        let third = song("tr_3")

        harness.controller.play([first, second, duplicate, third], startingAt: 2)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }
        #expect(harness.controller.queue.currentIndex == 2)

        harness.controller.setShuffle(true)
        #expect(harness.controller.isShuffled)
        // The current entry (original index 2) stays first; the rest reverses.
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_3", "tr_2", "tr_1"])
        #expect(harness.controller.queue.songs.map(\.title) == ["First Again", "Song tr_3", "Song tr_2", "First"])
        #expect(harness.controller.queue.currentIndex == 0)
        #expect(harness.engine.loadRecords.count == 1)

        // Turning shuffle off restores the order with the same entry playing.
        harness.controller.setShuffle(false)
        #expect(!harness.controller.isShuffled)
        #expect(harness.controller.queue.songs.map(\.title) == ["First", "Song tr_2", "First Again", "Song tr_3"])
        #expect(harness.controller.queue.currentIndex == 2)
        #expect(harness.engine.loadRecords.count == 1)
        #expect(harness.media.lastState?.song.title == "First Again")
        #expect(harness.media.lastState?.isShuffled == false)
    }

    /// Checks repeat one replays the song and manual Next still moves on.
    @MainActor
    @Test func repeatOneReplaysAndNextMovesOn() async throws {
        let harness = try PlaybackHarness(handler: storedHandler())
        defer { harness.shutdown() }

        harness.controller.play([song("tr_1", duration: 60), song("tr_2", duration: 60)], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let firstToken = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: firstToken)
        await poll { harness.controller.phase == .playing }

        harness.controller.setRepeatMode(.one)
        #expect(harness.media.lastState?.repeatMode == .one)
        harness.engine.emit(.ended, token: firstToken)
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(harness.controller.queue.currentIndex == 0)
        let secondToken = try #require(harness.engine.loadRecords.last).item.token
        #expect(secondToken != firstToken)

        harness.engine.emit(.playing, token: secondToken)
        await poll { harness.controller.phase == .playing }
        harness.controller.next()
        await poll { harness.engine.loadRecords.count == 3 }
        #expect(harness.controller.queue.currentIndex == 1)
    }

    /// Checks repeat all wraps to the start and reshuffles when shuffle is on,
    /// and repeat off ends at the end of the queue.
    @MainActor
    @Test func repeatAllWrapsAndRepeatOffEnds() async throws {
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }, handler: storedHandler())
        defer { harness.shutdown() }

        let songs = [song("tr_1"), song("tr_2"), song("tr_3")]
        harness.controller.setRepeatMode(.all)
        harness.controller.play(songs, startingAt: 0, shuffled: true)
        // Shuffled once: current first, the rest reversed.
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_3", "tr_2"])
        await poll { harness.engine.loadRecords.count == 1 }
        var token = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: token)

        // Advance to the last song in the shuffled order.
        for expectedIndex in 1...2 {
            harness.engine.emit(.ended, token: token)
            await poll { harness.engine.loadRecords.count == expectedIndex + 1 }
            token = try #require(harness.engine.loadRecords.last).item.token
            #expect(harness.controller.queue.currentIndex == expectedIndex)
            harness.engine.emit(.playing, token: token)
            await poll { harness.controller.phase == .playing }
        }

        // The end of the queue with repeat all reshuffles and starts over.
        harness.engine.emit(.ended, token: token)
        await poll { harness.engine.loadRecords.count == 4 }
        #expect(harness.controller.queue.currentIndex == 0)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_3", "tr_2", "tr_1"])
        let wrappedToken = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: wrappedToken)
        await poll { harness.controller.phase == .playing }

        // With repeat off the last song ends playback.
        harness.controller.setRepeatMode(.off)
        harness.controller.play([song("tr_9")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 5 }
        let lastToken = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: lastToken)
        harness.engine.emit(.ended, token: lastToken)
        await poll { harness.controller.phase == .idle }
    }

    /// Checks shuffle and repeat choices are saved and loaded by a new controller.
    @MainActor
    @Test func settingsSurviveNewController() async throws {
        let harness = try PlaybackHarness(handler: storedHandler())
        defer { harness.shutdown() }

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        harness.controller.setShuffle(true)
        harness.controller.setRepeatMode(.all)
        await poll {
            harness.library.playerSettings() == PlayerSettings(isShuffled: true, repeatMode: .all)
        }

        let library = LibraryStore(
            accountID: "account-1",
            supportDirectory: harness.directory,
            log: HSLog { _, _ in }
        )
        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
        let second = PlaybackController(
            engine: FakeEngine(),
            session: harness.session,
            media: FakeMediaPublisher(),
            rest: RestClient(connection: connection, http: harness.client),
            native: NativeAPI(connection: connection, http: harness.client),
            canAcquire: true,
            mediaDirectory: MediaDirectory(accountID: "second", cachesDirectory: harness.directory),
            library: library,
            songFiles: SongFiles(accountID: "second", cachesDirectory: harness.directory, supportDirectory: harness.directory, library: library),
            http: harness.client,
            clock: harness.clock
        )
        #expect(second.isShuffled)
        #expect(second.repeatMode == .all)
    }

    /// Checks the media command interface reaches shuffle, repeat and Now Playing state.
    @MainActor
    @Test func commandsReachController() async throws {
        let harness = try PlaybackHarness(handler: storedHandler())
        defer { harness.shutdown() }

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        let commands: any MediaCommandHandling = harness.controller
        commands.setShuffle(true)
        #expect(harness.controller.isShuffled)
        #expect(harness.media.lastState?.isShuffled == true)
        commands.setRepeatMode(.one)
        #expect(harness.controller.repeatMode == .one)
        #expect(harness.media.lastState?.repeatMode == .one)
    }

    /// Checks a pick while playing leaves the current song alone, shows as
    /// fetching, and switches when the acquisition completes.
    @MainActor
    @Test func pickWhilePlayingSwitchesWhenReady() async throws {
        let storedTarget = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_3", !storedTarget.get() {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([searchingRow("ac_3", targetID: "tr_3")])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let picked = Locked<[PlaySource]>([])
        harness.controller.onPicked = { source in
            picked.update { $0.append(source) }
        }

        let current = song("tr_1")
        let target = Song(id: "tr_3", title: "Remote", availability: .remote)
        harness.controller.play([current], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }
        let stopsBefore = harness.engine.stopCount

        let outcome = await harness.controller.pick(
            [current, target],
            startingAt: 1,
            shuffled: false,
            source: .album("al_1")
        )
        #expect(outcome == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_3"
            }
            return false
        }
        #expect(harness.controller.pendingPick?.songID == "tr_3")
        // The current song keeps playing and was never stopped.
        #expect(harness.controller.phase == .playing)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1"])
        #expect(harness.engine.stopCount == stopsBefore)
        #expect(harness.media.lastState?.song.id == "tr_1")
        #expect(picked.get().isEmpty)

        // The acquisition completes: the pick starts and reports its source.
        storedTarget.set(true)
        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_3",
            targetID: "tr_3",
            state: .completed
        )))
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(harness.controller.pendingPick == nil)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_3"])
        #expect(harness.controller.queue.currentIndex == 1)
        #expect(picked.get() == [.album("al_1")])
    }

    /// Checks a failed acquisition leaves the music playing and a second pick
    /// of the same song asks for a retry.
    @MainActor
    @Test func pickFailureKeepsPlayingAndRetries() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_3" {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([searchingRow("ac_3", targetID: "tr_3")])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        let target = Song(id: "tr_3", title: "Remote", availability: .remote)
        let first = await harness.controller.pick([target], startingAt: 0, shuffled: false, source: nil)
        #expect(first == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_3"
            }
            return false
        }
        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_3",
            targetID: "tr_3",
            state: .failed,
            failureReason: .noCandidates
        )))
        await poll {
            if case .failed(.acquisition(reason: .noCandidates, _)) = harness.controller.pendingPick?.state {
                return true
            }
            return false
        }
        #expect(harness.controller.phase == .playing)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1"])
        #expect(harness.media.lastState?.song.id == "tr_1")

        // Picking the same song again asks the server for a retry.
        let second = await harness.controller.pick([target], startingAt: 0, shuffled: false, source: nil)
        #expect(second == .fetching)
        await poll {
            harness.server.requests.filter { $0.path.hasSuffix("/rest/hsAcquire") }.count >= 2
        }
        let acquires = harness.server.requests.filter { $0.path.hasSuffix("/rest/hsAcquire") }
        #expect(acquires.count >= 2)
        #expect(acquires.last.flatMap { form($0, "retry") } == "1")
        #expect(harness.controller.phase == .playing)
    }

    /// Checks a pick without the acquire permission fails and leaves the music playing.
    @MainActor
    @Test func pickWithoutPermissionFails() async throws {
        let harness = try PlaybackHarness(handler: storedHandler(unavailable: ["tr_3"]))
        defer { harness.shutdown() }
        harness.controller.canAcquire = false

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        let target = Song(id: "tr_3", title: "Remote", availability: .remote)
        let outcome = await harness.controller.pick([target], startingAt: 0, shuffled: false, source: nil)
        #expect(outcome == .failed(.acquisition(reason: .permissionDenied, detail: nil)))
        #expect(harness.controller.pendingPick?.isFailed == true)
        #expect(harness.controller.phase == .playing)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1"])
    }

    /// Checks a newer pick drops the pending one and an unfinished pick returns replaced.
    @MainActor
    @Test func newerPickWinsAndUnfinishedPickIsReplaced() async throws {
        let gate = DispatchSemaphore(value: 0)
        let enteredSlow = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_2" {
                    enteredSlow.set(true)
                    gate.wait()
                }
                if id == "tr_4" || id == "tr_5" {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                let id = form(request, "id") ?? "tr_4"
                return acquireResponse([searchingRow("ac_\(id)", targetID: id)])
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
        let picked = Locked<[PlaySource]>([])
        harness.controller.onPicked = { source in
            picked.update { $0.append(source) }
        }

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        // A slow lookup for a stored song is replaced by a newer pick.
        let slowSong = song("tr_2")
        let slowPick = Task { @MainActor in
            await harness.controller.pick([slowSong], startingAt: 0, shuffled: false, source: .track("tr_2"))
        }
        await poll { enteredSlow.get() }
        let newer = await harness.controller.pick(
            [Song(id: "tr_4", title: "Remote", availability: .remote)],
            startingAt: 0,
            shuffled: false,
            source: .playlist("pl_1")
        )
        #expect(newer == .fetching)
        gate.signal()
        #expect(await slowPick.value == .replaced)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_tr_4"
            }
            return false
        }
        #expect(harness.controller.pendingPick?.songID == "tr_4")
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1"])
        #expect(picked.get().isEmpty)

        // A newer pick of another song drops the waiting one.
        _ = await harness.controller.pick(
            [Song(id: "tr_5", title: "Remote Too", availability: .remote)],
            startingAt: 0,
            shuffled: false,
            source: .playlist("pl_2")
        )
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_tr_5"
            }
            return false
        }
        #expect(harness.controller.pendingPick?.songID == "tr_5")
        await poll {
            harness.server.requests.contains { $0.path.hasSuffix("/rest/hsAbandonAcquisition") }
        }
        #expect(harness.controller.phase == .playing)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1"])
    }

    /// Checks the end of the queue starts a waiting pick at once and asks for
    /// its song again without abandoning the fetch.
    @MainActor
    @Test func queueEndStartsPendingPick() async throws {
        let storedTarget = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_3", !storedTarget.get() {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([searchingRow("ac_3", targetID: "tr_3")])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        let target = Song(id: "tr_3", title: "Remote", availability: .remote)
        let outcome = await harness.controller.pick([target], startingAt: 0, shuffled: false, source: nil)
        #expect(outcome == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_3"
            }
            return false
        }

        // The queue ends while the pick is still fetching: the pick starts now.
        harness.engine.emit(.ended, token: token)
        await poll {
            if case .waiting(let acquisition) = harness.controller.phase {
                return acquisition.id == "ac_3"
            }
            return false
        }
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_3"])
        #expect(harness.controller.queue.currentIndex == 0)
        #expect(harness.controller.pendingPick == nil)

        storedTarget.set(true)
        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_3",
            targetID: "tr_3",
            state: .completed
        )))
        await poll { harness.engine.loadRecords.count == 2 }
        let requests = harness.server.requests
        #expect(!requests.contains { $0.path.hasSuffix("/rest/hsAbandonAcquisition") })
    }

    /// Checks Next on the last song starts a waiting pick the same way.
    @MainActor
    @Test func nextOnLastSongStartsWaitingPick() async throws {
        let storedTarget = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_3", !storedTarget.get() {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([searchingRow("ac_3", targetID: "tr_3")])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        let target = Song(id: "tr_3", title: "Remote", availability: .remote)
        let outcome = await harness.controller.pick([target], startingAt: 0, shuffled: false, source: nil)
        #expect(outcome == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_3"
            }
            return false
        }

        harness.controller.next()
        await poll {
            if case .waiting(let acquisition) = harness.controller.phase {
                return acquisition.id == "ac_3"
            }
            return false
        }
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_3"])
        #expect(harness.controller.queue.currentIndex == 0)
        #expect(harness.controller.pendingPick == nil)

        storedTarget.set(true)
        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_3",
            targetID: "tr_3",
            state: .completed
        )))
        await poll { harness.engine.loadRecords.count == 2 }
        let requests = harness.server.requests
        #expect(!requests.contains { $0.path.hasSuffix("/rest/hsAbandonAcquisition") })
    }

    /// Checks a pick whose lookup finishes after the queue ended starts at once.
    @MainActor
    @Test func queueEndDuringLookupStartsPick() async throws {
        let gate = DispatchSemaphore(value: 0)
        let enteredSlow = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_3", !enteredSlow.get() {
                    enteredSlow.set(true)
                    gate.wait()
                }
                if id == "tr_3" {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                let id = requestID(request) ?? ""
                return acquireResponse([searchingRow("ac_\(id)", targetID: id)])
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

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        let target = Song(id: "tr_3", title: "Remote", availability: .remote)
        let pending = Task { @MainActor in
            await harness.controller.pick([target], startingAt: 0, shuffled: false, source: nil)
        }
        await poll { enteredSlow.get() }
        harness.engine.emit(.ended, token: token)
        await poll { harness.controller.phase == .idle }
        gate.signal()
        #expect(await pending.value == .started)
        await poll {
            if case .waiting(let acquisition) = harness.controller.phase {
                return acquisition.id == "ac_tr_3"
            }
            return false
        }
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_3"])
        #expect(harness.controller.pendingPick == nil)
    }

    /// Checks Next on the last song pauses when the last pick failed.
    @MainActor
    @Test func nextWithFailedPickPauses() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_1" {
                    return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
                }
                return songResponse(id: id, contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([searchingRow("ac_3", targetID: "tr_3")])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        let target = Song(id: "tr_3", title: "Remote", availability: .remote)
        let outcome = await harness.controller.pick([target], startingAt: 0, shuffled: false, source: nil)
        #expect(outcome == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_3"
            }
            return false
        }
        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_3",
            targetID: "tr_3",
            state: .failed,
            failureReason: .noCandidates
        )))
        await poll {
            if case .failed(.acquisition(reason: .noCandidates, _)) = harness.controller.pendingPick?.state {
                return true
            }
            return false
        }

        harness.controller.next()
        await poll { harness.controller.phase == .paused }
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1"])
        #expect(harness.controller.pendingPick?.songID == "tr_3")
    }

    /// Checks picking the waiting song again keeps its fetch and takes the newer plan.
    @MainActor
    @Test func repickingWaitingSongKeepsItsFetch() async throws {
        let storedTarget = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_3", !storedTarget.get() {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([searchingRow("ac_3", targetID: "tr_3")])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let picked = Locked<[PlaySource]>([])
        harness.controller.onPicked = { source in
            picked.update { $0.append(source) }
        }

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        let remote = Song(id: "tr_3", title: "Remote", availability: .remote)
        let first = await harness.controller.pick(
            [song("tr_1"), remote],
            startingAt: 1,
            shuffled: false,
            source: .album("al_1")
        )
        #expect(first == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_3"
            }
            return false
        }

        let second = await harness.controller.pick(
            [remote],
            startingAt: 0,
            shuffled: false,
            source: .playlist("pl_1")
        )
        #expect(second == .fetching)
        let acquires = harness.server.requests.filter { $0.path.hasSuffix("/rest/hsAcquire") }
        #expect(acquires.count == 1)
        #expect(harness.controller.phase == .playing)

        storedTarget.set(true)
        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_3",
            targetID: "tr_3",
            state: .completed
        )))
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_3"])
        #expect(harness.controller.queue.currentIndex == 0)
        #expect(harness.controller.pendingPick == nil)
        #expect(picked.get() == [.playlist("pl_1")])
        let requests = harness.server.requests
        #expect(!requests.contains { $0.path.hasSuffix("/rest/hsAbandonAcquisition") })
    }

    /// Checks dropping a waiting pick does not abandon the fetch of a song that is playing.
    @MainActor
    @Test func droppedPickKeepsCurrentFetch() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_1" {
                    return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
                }
                return songResponse(id: id, contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                let id = requestID(request) ?? ""
                return acquireResponse([searchingRow("ac_\(id)", targetID: id)])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let remote = Song(id: "tr_3", title: "Remote", availability: .remote)
        harness.controller.play([remote], startingAt: 0)
        await poll {
            if case .waiting(let acquisition) = harness.controller.phase {
                return acquisition.id == "ac_tr_3"
            }
            return false
        }

        // Picking the song that is still being fetched waits for the same song.
        let first = await harness.controller.pick([remote], startingAt: 0, shuffled: false, source: nil)
        #expect(first == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_tr_3"
            }
            return false
        }

        // Picking another song drops that pick; the playing song keeps its fetch.
        let other = Song(id: "tr_4", title: "Other", availability: .remote)
        let second = await harness.controller.pick([other], startingAt: 0, shuffled: false, source: nil)
        #expect(second == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_tr_4"
            }
            return false
        }
        try? await Task.sleep(for: .milliseconds(80))
        let requests = harness.server.requests
        #expect(!requests.contains { $0.path.hasSuffix("/rest/hsAbandonAcquisition") })
        #expect(harness.controller.pendingPick?.songID == "tr_4")
    }

    /// Checks Next keeps the fetch of a waiting pick it does not drop.
    @MainActor
    @Test func nextKeepsWaitingPicksFetch() async throws {
        let abandonRequests = Locked(0)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_1" {
                    return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
                }
                return songResponse(id: id, contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                let id = requestID(request) ?? ""
                return acquireResponse([searchingRow("ac_\(id)", targetID: id)])
            }
            if request.path.hasSuffix("/rest/hsAbandonAcquisition") {
                abandonRequests.update { $0 += 1 }
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let remote = Song(id: "tr_3", title: "Remote", availability: .remote)
        harness.controller.play([remote, song("tr_1")], startingAt: 0)
        await poll {
            if case .waiting(let acquisition) = harness.controller.phase {
                return acquisition.id == "ac_tr_3"
            }
            return false
        }
        let picked = await harness.controller.pick([remote], startingAt: 0, shuffled: false, source: nil)
        #expect(picked == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_tr_3"
            }
            return false
        }

        harness.controller.next()
        await poll { harness.engine.loadRecords.count == 1 }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(abandonRequests.get() == 0)
        #expect(harness.controller.pendingPick?.songID == "tr_3")
        #expect(harness.controller.queue.currentIndex == 1)
    }

    /// Checks a queue pick jumps at once to a stored song and remembers a
    /// remote one by its place in the original order while shuffling changes.
    @MainActor
    @Test func queuePickSurvivesShuffling() async throws {
        let storedTarget = Locked(false)
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }) { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_3", !storedTarget.get() {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([searchingRow("ac_3", targetID: "tr_3")])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let songs = [song("tr_1"), song("tr_2"), song("tr_3")]
        harness.controller.play(songs, startingAt: 0, shuffled: true)
        // Shuffled once: tr_1 first, the rest reversed.
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_3", "tr_2"])
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        // Picking a stored queue song jumps to it at once.
        let stored = await harness.controller.pick(queueIndex: 2)
        #expect(stored == .started)
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(harness.controller.queue.currentIndex == 2)
        #expect(harness.controller.queue.entries[2].song.id == "tr_2")
        let secondToken = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: secondToken)
        await poll { harness.controller.phase == .playing }

        // Picking the remote queue song remembers its original index 2 (tr_3).
        let remote = await harness.controller.pick(queueIndex: 1)
        #expect(remote == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_3"
            }
            return false
        }

        // Shuffling off while it fetches keeps the pick on tr_3.
        harness.controller.setShuffle(false)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_1", "tr_2", "tr_3"])
        #expect(harness.controller.queue.currentIndex == 1)
        storedTarget.set(true)
        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_3",
            targetID: "tr_3",
            state: .completed
        )))
        await poll { harness.engine.loadRecords.count == 3 }
        #expect(harness.controller.queue.currentIndex == 2)
        #expect(harness.controller.queue.entries[2].song.id == "tr_3")
        #expect(harness.controller.pendingPick == nil)
    }

    /// Checks an availability event updates every copy of a song in the queue.
    @MainActor
    @Test func availabilityEventUpdatesShuffledQueue() async throws {
        let harness = try PlaybackHarness(shuffle: { $0.reversed() }, handler: storedHandler())
        defer { harness.shutdown() }

        let remote = Song(id: "tr_3", title: "Remote", availability: .remote)
        let duplicate = Song(id: "tr_3", title: "Remote Again", availability: .remote)
        harness.controller.play([remote, song("tr_1"), duplicate], startingAt: 1, shuffled: true)
        // Shuffled once: the current song tr_1 first, the rest reversed.
        #expect(harness.controller.queue.songs.map(\.title) == ["Song tr_1", "Remote Again", "Remote"])
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        harness.controller.apply(.trackAvailability(songID: "tr_3", availability: .local))
        #expect(harness.controller.queue.songs.map(\.availability) == [.local, .local, .local])
        #expect(harness.controller.queue.songs.map(\.title) == ["Song tr_1", "Remote Again", "Remote"])

        // Turning shuffle off restores the original order with both copies updated.
        harness.controller.setShuffle(false)
        #expect(harness.controller.queue.songs.map(\.title) == ["Remote", "Song tr_1", "Remote Again"])
        #expect(harness.controller.queue.songs.map(\.availability) == [.local, .local, .local])
        #expect(harness.controller.queue.currentIndex == 1)
    }

    /// Checks an availability event reaches another song in a waiting pick's list.
    @MainActor
    @Test func availabilityEventReachesWaitingPickList() async throws {
        let storedTarget = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_3", !storedTarget.get() {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([searchingRow("ac_3", targetID: "tr_3")])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        let remote = Song(id: "tr_3", title: "Remote", availability: .remote)
        let other = Song(id: "tr_4", title: "Other", availability: .remote)
        let outcome = await harness.controller.pick([remote, other], startingAt: 0, shuffled: false, source: nil)
        #expect(outcome == .fetching)
        await poll {
            if case .waiting(let acquisition) = harness.controller.pendingPick?.state {
                return acquisition.id == "ac_3"
            }
            return false
        }

        harness.controller.apply(.trackAvailability(songID: "tr_4", availability: .cached))
        storedTarget.set(true)
        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_3",
            targetID: "tr_3",
            state: .completed
        )))
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_3", "tr_4"])
        #expect(harness.controller.queue.songs.map(\.availability) == [.remote, .cached])
    }
}

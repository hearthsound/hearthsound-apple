// SPDX-License-Identifier: MPL-2.0
// PlaybackControllerTests: stored and catalog songs, growing streams, skips,
// recovery, seeking, session interruptions and output loss.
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

@Suite("PlaybackController")
struct PlaybackControllerTests {
    /// Checks a stored song loads raw, plays, pauses, resumes and tracks position.
    @MainActor
    @Test func storedSongPlaysPausesAndResumes() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac", duration: 120)
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        #expect(harness.controller.phase == .resolving)
        await poll { harness.engine.loadRecords.count == 1 }

        let load = try #require(harness.engine.loadRecords.first)
        #expect(load.item.token == 1)
        #expect(load.item.contentType == "audio/flac")
        #expect(load.item.timeBase == 0)
        #expect(load.position == 0)
        #expect(load.playing)
        #expect(harness.session.activateCount == 1)
        #expect(harness.controller.phase == .buffering)
        #expect(harness.controller.duration == 120)
        #expect(harness.controller.file?.quality?.format == "flac")

        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        #expect(harness.media.lastState?.phase == .playing)
        #expect(harness.media.lastState?.song.id == "tr_1")

        harness.engine.emit(.position(12, received: nil), token: load.item.token)
        await poll { harness.controller.position == 12 }

        harness.controller.pause()
        await poll { harness.engine.pauseCount == 1 }
        #expect(harness.controller.phase == .paused)
        #expect(!harness.controller.isPlayRequested)
        #expect(harness.media.lastState?.phase == .paused)

        let resumedAt = Date()
        harness.controller.play()
        await poll { harness.controller.phase == .playing }
        // The pause is not counted as time the song moved on.
        #expect(harness.controller.position == 12)
        #expect(harness.controller.positionDate >= resumedAt)
        await poll { harness.engine.playCount == 1 }
        #expect(harness.controller.isPlayRequested)
        #expect(harness.session.activateCount == 1)
    }

    /// Checks a catalog song walks through resolving, searching, downloading,
    /// buffering and playing, and that Now Playing is published along the way.
    @MainActor
    @Test func catalogSongThroughEveryState() async throws {
        let stored = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return stored.get()
                    ? songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
                    : songResponse(id: "tr_1", contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([#"{"id":"ac_1","targetId":"tr_1","state":"searching"}"#])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Catalog", artists: [], duration: 180, availability: .remote)
        harness.controller.play([song], startingAt: 0)
        #expect(harness.controller.phase == .resolving)
        await poll {
            if case .waiting(let acquisition) = harness.controller.phase {
                return acquisition.id == "ac_1" && acquisition.state == .searching
            }
            return false
        }
        #expect(harness.engine.loadRecords.isEmpty)

        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_1",
            targetID: "tr_1",
            state: .downloading,
            percent: 40
        )))
        await poll {
            if case .waiting(let acquisition) = harness.controller.phase {
                return acquisition.state == .downloading && acquisition.percent == 40
            }
            return false
        }
        #expect(harness.engine.loadRecords.isEmpty)
        #expect(harness.media.lastState?.phase == .buffering)

        stored.set(true)
        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_1",
            targetID: "tr_1",
            state: .completed,
            percent: 100
        )))
        await poll { harness.engine.loadRecords.count == 1 }
        #expect(harness.controller.phase == .buffering)
        let load = try #require(harness.engine.loadRecords.first)
        #expect(load.item.contentType == "audio/flac")
        #expect(load.playing)

        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        #expect(harness.media.lastState?.phase == .playing)
        harness.engine.emit(.duration(181), token: load.item.token)
        await poll { harness.controller.duration == 181 }
    }

    /// Checks a progressive acquisition row starts a growing stream with the
    /// growing parameters and no offset.
    @MainActor
    @Test func growingStart() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_1","state":"downloading","percent":10,"progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Growing", artists: [], duration: 180, availability: .acquiring)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }

        let load = try #require(harness.engine.loadRecords.first)
        #expect(load.item.contentType == "audio/ogg")
        #expect(load.item.timeBase == 0)
        #expect(load.position == 0)
        #expect(load.playing)
        #expect(harness.controller.phase == .buffering)

        await poll { harness.server.requests.contains { $0.path.hasSuffix("/rest/stream") } }
        let streamRequest = try #require(harness.server.requests.first { $0.path.hasSuffix("/rest/stream") })
        #expect(streamRequest.queryValue("format") == "opus")
        #expect(streamRequest.queryValue("maxBitRate") == "256")
        #expect(streamRequest.queryValue("hsHandoff") == "client")
        #expect(streamRequest.queryValue("hearthsound") == "1")
        #expect(streamRequest.queryValue("timeOffset") == nil)

        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(5, received: 30), token: load.item.token)
        await poll { harness.controller.received == 30 }
        #expect(harness.controller.position == 5)
        #expect(harness.controller.isGrowingStream)
        #expect(harness.controller.file == nil)
    }

    /// A lookup while a growing stream plays never gives it a stored file, so no quality label appears early.
    @MainActor
    @Test func refreshDuringGrowingKeepsNoFile() async throws {
        let stored = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return stored.get()
                    ? songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
                    : songResponse(id: "tr_1", contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_1","state":"downloading","percent":10,"progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Growing", artists: [], duration: 180, availability: .acquiring)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }

        stored.set(true)
        harness.controller.refreshCurrentSong()
        await poll {
            harness.server.requests.filter { $0.path.hasSuffix("/rest/getSong") }.count >= 2
        }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(harness.controller.file == nil)
        #expect(harness.controller.isGrowingStream)
    }

    /// Checks a pause while waiting for the acquisition makes the song load paused.
    @MainActor
    @Test func pauseWhileWaitingLoadsPaused() async throws {
        let stored = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return stored.get()
                    ? songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
                    : songResponse(id: "tr_1", contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([#"{"id":"ac_1","targetId":"tr_1","state":"searching"}"#])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Catalog", artists: [], duration: 180, availability: .remote)
        harness.controller.play([song], startingAt: 0)
        await poll {
            if case .waiting(let acquisition) = harness.controller.phase {
                return acquisition.id == "ac_1"
            }
            return false
        }
        harness.controller.pause()
        #expect(!harness.controller.isPlayRequested)
        #expect(harness.engine.loadRecords.isEmpty)

        stored.set(true)
        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_1",
            targetID: "tr_1",
            state: .completed
        )))
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        #expect(!load.playing)
        #expect(harness.controller.phase == .paused)
        #expect(harness.session.activateCount == 0)
    }

    /// Checks a late answer for a song the queue left is dropped after next().
    @MainActor
    @Test func lateAnswerAfterNextIsDropped() async throws {
        let gate = DispatchSemaphore(value: 0)
        let firstSeen = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_a" {
                    firstSeen.set(true)
                    gate.wait()
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            return audioResponse()
        }
        defer {
            gate.signal()
            harness.shutdown()
        }

        let songs = [
            Song(id: "tr_a", title: "A", artists: [], duration: 120, availability: .local),
            Song(id: "tr_b", title: "B", artists: [], duration: 100, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { firstSeen.get() }
        harness.controller.next()
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        #expect(harness.controller.queue.currentIndex == 1)
        #expect(load.item.token == 2)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }

        gate.signal()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(harness.controller.queue.currentIndex == 1)
        #expect(harness.engine.loadRecords.count == 1)
        #expect(harness.controller.phase == .playing)
    }

    /// Checks three automatically skipped failures in a row end in a failure.
    @MainActor
    @Test func threeSkipsThenStop() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_a" {
                    return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
                }
                return songResponse(id: id, contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                let id = requestID(request) ?? ""
                return acquireResponse([
                    "{\"id\":\"ac_\(id)\",\"targetId\":\"\(id)\",\"state\":\"failed\",\"failureReason\":\"no-candidates\",\"failureDetail\":\"Nothing found\"}",
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let songs = ["tr_a", "tr_b", "tr_c", "tr_d", "tr_e"].map { id in
            Song(
                id: id,
                title: id,
                artists: [],
                duration: 120,
                availability: id == "tr_a" ? .local : .remote
            )
        }
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.ended, token: load.item.token)

        let expected = PlaybackController.Phase.failed(.acquisition(
            reason: .noCandidates,
            detail: "Nothing found"
        ))
        await poll { harness.controller.phase == expected }
        #expect(harness.controller.phase == expected)
        #expect(harness.controller.queue.currentIndex == 4)
        #expect(harness.engine.loadRecords.count == 1)
    }

    /// Checks a chosen song stays failed instead of being skipped.
    @MainActor
    @Test func chosenSongIsNotSkipped() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_a" {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_a","targetId":"tr_a","state":"failed","failureReason":"no-candidates","failureDetail":"Nothing found"}"#,
                ])
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let songs = [
            Song(id: "tr_a", title: "A", artists: [], duration: 120, availability: .remote),
            Song(id: "tr_b", title: "B", artists: [], duration: 120, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        let expected = PlaybackController.Phase.failed(.acquisition(
            reason: .noCandidates,
            detail: "Nothing found"
        ))
        await poll { harness.controller.phase == expected }
        #expect(harness.controller.phase == expected)
        #expect(harness.controller.queue.currentIndex == 0)
        #expect(harness.engine.loadRecords.isEmpty)
    }

    /// Checks a raw decoding failure reloads once as a transcode at the position.
    @MainActor
    @Test func rawToTranscodeFallback() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Raw", artists: [], duration: 180, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.position(12, received: nil), token: token)
        await poll { harness.controller.position == 12 }
        harness.engine.emit(.failed(.decoding), token: token)
        await poll { harness.engine.loadRecords.count == 2 }

        let second = try #require(harness.engine.loadRecords.last)
        #expect(second.item.contentType == "audio/ogg")
        #expect(second.item.timeBase == 12)
        #expect(second.item.token == token)
        #expect(second.position == 0)
        #expect(second.playing)
        #expect(harness.controller.position == 12)
        #expect(harness.controller.phase == .buffering)
        #expect(harness.session.activateCount == 1)

        await poll { harness.server.requests.contains { $0.queryValue("timeOffset") != nil } }
        let streamRequest = try #require(harness.server.requests.last { $0.queryValue("timeOffset") != nil })
        #expect(streamRequest.path.hasSuffix("/rest/stream"))
        #expect(streamRequest.queryValue("format") == "opus")
        #expect(streamRequest.queryValue("timeOffset") == "12.000")
    }

    /// Checks seeking beyond a transcode reloads it with an offset and time base.
    @MainActor
    @Test func seekBeyondTranscode() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/x-wavpack", suffix: "wv")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "WavPack", artists: [], duration: 180, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        #expect(first.item.contentType == "audio/ogg")
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }

        harness.engine.seekResult = false
        harness.controller.seek(to: 30)
        await poll { harness.engine.loadRecords.count == 2 }

        #expect(harness.engine.seekPositions == [30])
        let second = try #require(harness.engine.loadRecords.last)
        #expect(second.item.timeBase == 30)
        #expect(second.position == 0)
        #expect(second.playing)
        #expect(harness.controller.position == 30)
        #expect(harness.controller.phase == .buffering)
        await poll { harness.server.requests.contains { $0.queryValue("timeOffset") != nil } }
        let streamRequest = try #require(harness.server.requests.last { $0.queryValue("timeOffset") != nil })
        #expect(streamRequest.path.hasSuffix("/rest/stream"))
        #expect(streamRequest.queryValue("format") == "opus")
        #expect(streamRequest.queryValue("timeOffset") == "30.000")
    }

    /// Checks a surround file plays as a stereo transcode and seeks to a whole second,
    /// both when the server does not report the channel count and when it does.
    @MainActor
    @Test func surroundPlaysAsStereoTranscode() async throws {
        for channels in [0, 6] {
            try await checkSurroundTranscode(channels: channels)
        }
    }

    /// Checks one surround channel count plays as a stereo transcode and seeks to a whole second.
    ///
    /// - Parameter channels: The channel count the server reports, or zero when it does not say.
    @MainActor
    private func checkSurroundTranscode(channels: Int) async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/x-wavpack", suffix: "wv", channels: channels)
            }
            if request.path.hasSuffix("/rest/getTranscodeStream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Surround", artists: [], duration: 180, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        harness.engine.seekResult = false
        harness.controller.seek(to: 30.7)
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(harness.engine.loadRecords.last?.item.timeBase == 30)
        await poll { harness.server.requests.contains { $0.queryValue("offset") == "30" } }
        let request = try #require(harness.server.requests.last { $0.queryValue("offset") == "30" })
        #expect(request.path.hasSuffix("/rest/getTranscodeStream"))
        #expect(request.queryValue("mediaId") == "tr_1")
        #expect(request.queryValue("transcodeParams") == "opus-256-2")
    }

    /// Checks an early end of a growing stream counts as a failure, reloads as
    /// growing from zero and exhausts the retry budget.
    @MainActor
    @Test func earlyEndOfGrowingStream() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_1","state":"downloading","progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Growing", artists: [], duration: 180, availability: .acquiring)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(10, received: 20), token: first.item.token)
        await poll { harness.controller.position == 10 }
        harness.engine.emit(.ended, token: first.item.token)

        await poll { harness.controller.phase == .recovering }
        await waitForDeadline(harness.clock, after: 0.5)
        harness.clock.advance(by: .seconds(0.51))
        await poll { harness.engine.loadRecords.count == 2 }
        let second = try #require(harness.engine.loadRecords.last)
        #expect(second.item.contentType == "audio/ogg")
        #expect(second.position == 0)
        #expect(second.playing)

        // Second early end: the next delay is 2 seconds.
        harness.engine.emit(.playing, token: second.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.ended, token: second.item.token)
        await poll { harness.controller.phase == .recovering }
        await waitForDeadline(harness.clock, after: 2.0)
        harness.clock.advance(by: .seconds(2.01))
        await poll { harness.engine.loadRecords.count == 3 }
        let third = try #require(harness.engine.loadRecords.last)

        // Third early end exhausts the budget.
        harness.engine.emit(.playing, token: third.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.ended, token: third.item.token)
        let expected = PlaybackController.Phase.failed(.playback(.unreachable))
        await poll { harness.controller.phase == expected }
        #expect(harness.controller.phase == expected)
        #expect(harness.engine.loadRecords.count == 3)
    }

    /// Checks a failed growing stream reloads as the stored file when one exists now.
    @MainActor
    @Test func growingFailureReloadsStoredWhenAvailable() async throws {
        let stored = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return stored.get()
                    ? songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
                    : songResponse(id: "tr_1", contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_1","state":"downloading","progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Growing", artists: [], duration: 180, availability: .acquiring)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(20, received: 40), token: first.item.token)
        await poll { harness.controller.position == 20 }
        stored.set(true)
        harness.engine.emit(.failed(.unreachable), token: first.item.token)

        await poll { harness.engine.loadRecords.count == 2 }
        let second = try #require(harness.engine.loadRecords.last)
        #expect(second.item.contentType == "audio/flac")
        #expect(second.position == 20)
        #expect(second.item.timeBase == 0)
        #expect(second.playing)
        #expect(harness.controller.position == 20)
        #expect(harness.controller.file?.quality?.format == "flac")
    }

    /// Checks interruption remembers whether it played, honours both
    /// recommendations, output loss pauses, and 60 s paused releases the session.
    @MainActor
    @Test func interruptionAndOutputLoss() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        harness.session.emit(.interrupted)
        await poll { harness.controller.phase == .paused }
        await poll { harness.engine.pauseCount == 1 }
        #expect(!harness.controller.isPlayRequested)

        harness.session.emit(.resumeRecommended(true))
        await poll { harness.controller.phase == .playing }
        await poll { harness.engine.playCount == 1 }

        // Interruption then a "do not resume" recommendation stays paused.
        harness.session.emit(.interrupted)
        await poll { harness.controller.phase == .paused }
        harness.session.emit(.resumeRecommended(false))
        try? await Task.sleep(for: .milliseconds(60))
        #expect(harness.controller.phase == .paused)
        #expect(harness.engine.playCount == 1)

        // A manual play resumes; output loss pauses again.
        harness.controller.play()
        await poll { harness.controller.phase == .playing }
        await poll { harness.engine.playCount == 2 }
        harness.session.emit(.outputLost)
        await poll { harness.controller.phase == .paused }
        #expect(!harness.controller.isPlayRequested)

        // 60 seconds paused releases the session.
        await waitForDeadline(harness.clock, after: 60)
        harness.clock.advance(by: .seconds(60.1))
        await poll { harness.session.deactivateCount == 1 }
        #expect(harness.session.deactivateCount == 1)
    }

    /// Checks an interruption while already paused does not resume on a
    /// positive recommendation.
    @MainActor
    @Test func interruptionWhilePausedDoesNotResume() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }
        harness.controller.pause()
        await poll { harness.controller.phase == .paused }

        harness.session.emit(.interrupted)
        harness.session.emit(.resumeRecommended(true))
        try? await Task.sleep(for: .milliseconds(60))
        #expect(harness.controller.phase == .paused)
        #expect(harness.engine.playCount == 0)
    }

    /// Checks Ogg Vorbis is transcoded to Opus while an Opus file is streamed raw.
    @MainActor
    @Test func oggDeliveryFollowsSuffix() async throws {
        for (suffix, expectedFormat) in [("ogg", "opus"), ("opus", "raw")] {
            let harness = try PlaybackHarness { request in
                if request.path.hasSuffix("/rest/getSong") {
                    return songResponse(id: "tr_1", contentType: "audio/ogg", suffix: suffix)
                }
                if request.path.hasSuffix("/rest/stream") {
                    return audioResponse()
                }
                return envelope("")
            }
            defer { harness.shutdown() }

            let song = Song(id: "tr_1", title: "Ogg", artists: [], duration: 120, availability: .local)
            harness.controller.play([song], startingAt: 0)
            await poll { harness.server.requests.contains { $0.path.hasSuffix("/rest/stream") } }
            let streamRequest = try #require(harness.server.requests.first { $0.path.hasSuffix("/rest/stream") })
            #expect(streamRequest.queryValue("format") == expectedFormat)
        }
    }

    /// Checks interrupt re-activates the session on the first resume.
    @MainActor
    @Test func interruptionReactivatesSession() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }
        #expect(harness.session.activateCount == 1)

        harness.session.emit(.interrupted)
        await poll { harness.controller.phase == .paused }
        harness.session.emit(.resumeRecommended(true))
        await poll { harness.controller.phase == .playing }
        #expect(harness.session.activateCount == 2)
    }

    /// Checks a session activation failure leaves the song paused, not skipped.
    @MainActor
    @Test func activationFailureStaysPaused() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        harness.session.activationError = HSError.invalid(detail: "no session")
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        #expect(!load.playing)
        #expect(harness.controller.phase == .paused)
        #expect(harness.controller.queue.currentIndex == 0)
        #expect(!harness.controller.isPlayRequested)
        #expect(harness.engine.stopCount == 1)
    }

    /// Checks a transient song lookup retries instead of skipping.
    @MainActor
    @Test func lookupFailureRetries() async throws {
        let lookups = Locked(0)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let count = lookups.update { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    return StubResponse(status: 503)
                }
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.controller.phase == .recovering }
        #expect(lookups.get() == 1)
        #expect(harness.engine.loadRecords.isEmpty)
        #expect(harness.controller.queue.currentIndex == 0)
        await waitForDeadline(harness.clock, after: 0.5)
        harness.clock.advance(by: .seconds(0.51))
        await poll { harness.engine.loadRecords.count == 1 }
        #expect(lookups.get() == 2)
        #expect(harness.controller.queue.currentIndex == 0)
    }

    /// Checks an unauthorized song lookup fails without skipping the queue or repeating the callback.
    @MainActor
    @Test func unauthorizedLookupDoesNotSkip() async throws {
        let unauthorized = Locked(0)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_a" {
                    return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
                }
                if id == "tr_b" {
                    return StubResponse(status: 401)
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        harness.controller.onUnauthorized = { unauthorized.update { $0 += 1 } }
        let songs = ["tr_a", "tr_b", "tr_c"].map { id in
            Song(id: id, title: id, artists: [], duration: 120, availability: .local)
        }
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.ended, token: first.item.token)

        let expected = PlaybackController.Phase.failed(.playback(.unauthorized))
        await poll { harness.controller.phase == expected }
        #expect(harness.controller.queue.currentIndex == 1)
        #expect(unauthorized.get() == 1)
        #expect(harness.engine.loadRecords.count == 1)
    }

    /// Checks a paused song that fails does not skip to the next song.
    @MainActor
    @Test func pausedFailureDoesNotSkip() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_a" || id == "tr_c" {
                    return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
                }
                return songResponse(id: id, contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([#"{"id":"ac_b","targetId":"tr_b","state":"searching"}"#])
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let songs = [
            Song(id: "tr_a", title: "A", artists: [], duration: 120, availability: .local),
            Song(id: "tr_b", title: "B", artists: [], duration: 120, availability: .remote),
            Song(id: "tr_c", title: "C", artists: [], duration: 120, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.ended, token: first.item.token)
        await poll {
            if case .waiting(let acquisition) = harness.controller.phase {
                return acquisition.id == "ac_b"
            }
            return false
        }
        harness.controller.pause()
        harness.controller.apply(.acquisitionUpdated(Acquisition(
            id: "ac_b",
            targetID: "tr_b",
            state: .failed,
            failureReason: .noCandidates,
            failureDetail: "Nothing found"
        )))
        let expected = PlaybackController.Phase.failed(.acquisition(
            reason: .noCandidates,
            detail: "Nothing found"
        ))
        await poll { harness.controller.phase == expected }
        #expect(harness.controller.queue.currentIndex == 1)
        #expect(harness.engine.loadRecords.count == 1)
    }

    /// Checks a growing stream within the early-end tolerance advances the queue.
    @MainActor
    @Test func shortGrowingEndAdvancesQueue() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_g" {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_g","state":"downloading","progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let songs = [
            Song(id: "tr_g", title: "Growing", artists: [], duration: 181, availability: .acquiring),
            Song(id: "tr_next", title: "Next", artists: [], duration: 120, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(177, received: 181), token: first.item.token)
        await poll { harness.controller.position == 177 }
        harness.engine.emit(.ended, token: first.item.token)
        await poll { harness.controller.queue.currentIndex == 1 }
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(harness.controller.queue.currentIndex == 1)
    }

    /// Checks a stream opened with an old key reloads after a reconnect instead of rejecting the account.
    @MainActor
    @Test func oldKeyStreamReloadsAfterConnectionUpdate() async throws {
        let unauthorized = Locked(0)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        harness.controller.onUnauthorized = { unauthorized.update { $0 += 1 } }
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "hs_new_key",
            clientName: "c"
        )
        harness.controller.updateConnection(connection)
        harness.engine.emit(.failed(.unauthorized), token: first.item.token)
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(unauthorized.get() == 0)
        #expect(harness.engine.loadRecords.last?.item.contentType == "audio/flac")
    }

    /// Checks a stored song whose stream is refused while the key changes goes on with the new connection at its position.
    @MainActor
    @Test func storedSongSurvivesRefusalWhileConnectionChanges() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac", duration: 120)
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(30, received: nil), token: first.item.token)
        await poll { harness.controller.position == 30 }

        harness.controller.isConnectionChanging = true
        harness.engine.emit(.failed(.unauthorized), token: first.item.token)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(harness.controller.phase == .playing, "the refusal stopped playback during the change")

        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "hs_new_key", clientName: "c")
        harness.controller.updateConnection(connection)
        harness.controller.isConnectionChanging = false
        await waitForDeadline(harness.clock, after: 0.5)
        harness.clock.advance(by: .seconds(0.51))
        await poll { harness.engine.loadRecords.count == 2 }
        let second = try #require(harness.engine.loadRecords.last)
        #expect(second.position == 30)
        #expect(second.item.contentType == "audio/flac")
    }

    /// Checks a growing stream refused while the key changes takes the stored file it now has at its position.
    @MainActor
    @Test func growingStreamSurvivesRefusalWhileConnectionChanges() async throws {
        let stored = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return stored.get()
                    ? songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
                    : songResponse(id: "tr_1", contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_1","state":"downloading","progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Growing", artists: [], duration: 180, availability: .acquiring)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(20, received: 40), token: first.item.token)
        await poll { harness.controller.position == 20 }

        harness.controller.isConnectionChanging = true
        harness.engine.emit(.failed(.unauthorized), token: first.item.token)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(harness.controller.phase == .playing, "the refusal stopped playback during the change")

        stored.set(true)
        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "hs_new_key", clientName: "c")
        harness.controller.updateConnection(connection)
        harness.controller.isConnectionChanging = false
        await poll { harness.engine.loadRecords.count == 2 }
        let second = try #require(harness.engine.loadRecords.last)
        #expect(second.item.contentType == "audio/flac")
        #expect(second.position == 20)
        #expect(harness.controller.position == 20)
    }

    /// Checks a prepared next song refused while the key changes is prepared again on the new connection.
    @MainActor
    @Test func preparedNextSongRefusedWhileConnectionChangesIsPreparedAgain() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(
                    id: requestID(request) ?? "",
                    contentType: "audio/flac",
                    suffix: "flac",
                    duration: 120
                )
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let songs = ["tr_a", "tr_b"].map { id in
            Song(id: id, title: id, artists: [], duration: 120, availability: .local)
        }
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.duration(120), token: first.item.token)
        harness.engine.emit(.position(95, received: nil), token: first.item.token)
        await poll { harness.engine.nextCalls.contains { $0 != nil } }
        let preparedToken = try #require(harness.engine.nextCalls.compactMap { $0 }.last).token
        let callsBefore = harness.engine.nextCalls.count

        harness.controller.isConnectionChanging = true
        harness.engine.emit(.failed(.unauthorized), token: preparedToken)
        try? await Task.sleep(for: .milliseconds(60))
        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "hs_new_key", clientName: "c")
        harness.controller.updateConnection(connection)
        harness.controller.isConnectionChanging = false
        harness.engine.emit(.position(96, received: nil), token: first.item.token)
        await poll { harness.engine.nextCalls.count > callsBefore }
        #expect(harness.engine.nextCalls.count > callsBefore, "the refused next song was not prepared again")
        #expect(harness.engine.nextCalls.last??.token != preparedToken)
    }

    /// Checks media services reset recreates the engine and reloads the current position.
    @MainActor
    @Test func servicesResetReloadsPlayback() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(30, received: nil), token: first.item.token)
        await poll { harness.controller.position == 30 }

        harness.session.emit(.servicesReset)
        await poll { harness.engine.resetCount == 1 && harness.engine.loadRecords.count == 2 }
        let second = try #require(harness.engine.loadRecords.last)
        #expect(harness.engine.resetCount == 1)
        #expect(second.position == 30)
    }

    /// Checks late engine events cannot undo a pause.
    @MainActor
    @Test func lateEngineEventsDoNotResume() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }
        harness.controller.pause()
        await poll { harness.controller.phase == .paused }
        harness.engine.emit(.playing, token: token)
        harness.engine.emit(.paused, token: token)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(harness.controller.phase == .paused)
        #expect(!harness.controller.isPlayRequested)
    }

    /// Checks pausing right after Play prevents the deferred engine play.
    @MainActor
    @Test func pauseRightAfterPlayIsKept() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }
        harness.controller.pause()
        await poll { harness.controller.phase == .paused }
        let playsBefore = harness.engine.playCount
        harness.controller.play()
        harness.controller.pause()
        try? await Task.sleep(for: .milliseconds(60))
        #expect(harness.engine.playCount == playsBefore)
        #expect(harness.controller.phase == .paused)
        #expect(!harness.controller.isPlayRequested)
    }

    /// Checks the commands sent by the lock screen and headphones control playback.
    @MainActor
    @Test func systemCommandsControlPlayback() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: requestID(request) ?? "", contentType: "audio/flac", suffix: "flac")
            }
            return audioResponse()
        }
        defer { harness.shutdown() }
        let engine = harness.engine
        let controller = harness.controller
        let songs = [
            Song(id: "tr_a", title: "A", artists: [], duration: 180, availability: .local),
            Song(id: "tr_b", title: "B", artists: [], duration: 180, availability: .local),
        ]
        controller.play(songs, startingAt: 0)
        await poll { engine.loadRecords.count == 1 }
        engine.emit(.playing, token: try #require(engine.loadRecords.last).item.token)
        await poll { controller.phase == .playing }

        let commands = try #require(harness.media.commands)
        commands.pause()
        #expect(controller.phase == .paused)
        await poll { engine.pauseCount == 1 }
        #expect(engine.pauseCount == 1)
        let plays = engine.playCount
        commands.play()
        await poll { engine.playCount == plays + 1 }
        #expect(engine.playCount == plays + 1)
        commands.togglePlayPause()
        #expect(!controller.isPlayRequested)
        commands.togglePlayPause()
        #expect(controller.isPlayRequested)

        commands.next()
        #expect(harness.media.lastState?.song.id == "tr_b")
        await poll { engine.loadRecords.count == 2 }
        engine.emit(.playing, token: try #require(engine.loadRecords.last).item.token)
        await poll { controller.phase == .playing }
        commands.seek(to: 30)
        await poll { controller.position == 30 }
        #expect(engine.seekPositions == [30])

        // After three seconds the first press restarts the song, the second one goes back.
        commands.previous()
        #expect(harness.media.lastState?.song.id == "tr_b")
        #expect(controller.position == 0)
        commands.previous()
        #expect(harness.media.lastState?.song.id == "tr_a")
    }

    /// Checks Now Playing shows the new song even when both are resolving.
    @MainActor
    @Test func nowPlayingUpdatesWhileResolving() async throws {
        let gate = DispatchSemaphore(value: 0)
        let firstSeen = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_a" {
                    firstSeen.set(true)
                    gate.wait()
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            return envelope("")
        }
        defer {
            gate.signal()
            harness.shutdown()
        }
        let songs = [
            Song(id: "tr_a", title: "A", artists: [], duration: 120, availability: .local),
            Song(id: "tr_b", title: "B", artists: [], duration: 120, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { firstSeen.get() }
        #expect(harness.media.lastState?.song.id == "tr_a")
        harness.controller.next()
        #expect(harness.media.lastState?.song.id == "tr_b")
        await poll { harness.engine.loadRecords.count == 1 }
    }

    /// Checks growing retry count resets after returning to position 11.
    @MainActor
    @Test func growingRetryCountResetsAfterPositionAdvance() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_g", contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_g","state":"downloading","progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_g", title: "Growing", artists: [], duration: 180, availability: .acquiring)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(11, received: nil), token: first.item.token)
        await poll { harness.controller.position == 11 }
        harness.engine.emit(.failed(.unreachable), token: first.item.token)
        await poll { harness.controller.phase == .recovering }
        await waitForDeadline(harness.clock, after: 0.5)
        harness.clock.advance(by: .seconds(0.51))
        await poll { harness.engine.loadRecords.count == 2 }
        let second = try #require(harness.engine.loadRecords.last)
        harness.engine.emit(.playing, token: second.item.token)
        await poll { harness.controller.phase == .playing }
        await poll { harness.controller.position == 0 }
        harness.engine.emit(.position(11, received: nil), token: second.item.token)
        await poll { harness.controller.position == 11 }
        harness.engine.emit(.failed(.unreachable), token: second.item.token)
        await poll { harness.controller.phase == .recovering }
        await waitForDeadline(harness.clock, after: 0.5)
        harness.clock.advance(by: .seconds(0.51))
        await poll { harness.engine.loadRecords.count == 3 }
        #expect(harness.engine.loadRecords.count == 3)
    }

    /// Checks a cut growing stream keeps the catalog duration across the reload.
    @MainActor
    @Test func cutGrowingStreamRestoresDuration() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_g", contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_g","state":"downloading","progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_g", title: "Growing", artists: [], duration: 180, availability: .acquiring)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.duration(30), token: first.item.token)
        await poll { harness.controller.duration == 30 }
        harness.engine.emit(.ended, token: first.item.token)
        await poll { harness.controller.phase == .recovering }
        #expect(harness.controller.duration == 180)
        await waitForDeadline(harness.clock, after: 0.5)
        harness.clock.advance(by: .seconds(0.51))
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(harness.controller.duration == 180)
    }

    /// Checks a final failure still releases the audio session after 60 seconds.
    @MainActor
    @Test func finalFailureDeactivatesSession() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.failed(.unauthorized), token: token)
        let expected = PlaybackController.Phase.failed(.playback(.unauthorized))
        await poll { harness.controller.phase == expected }
        #expect(harness.session.activateCount == 1)
        await waitForDeadline(harness.clock, after: 60)
        harness.clock.advance(by: .seconds(60.1))
        await poll { harness.session.deactivateCount == 1 }
        #expect(harness.session.deactivateCount == 1)
    }

    /// Checks Next on the only song pauses it and keeps its position.
    @MainActor
    @Test func nextOnLastSongPauses() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Only", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(42, received: nil), token: token)
        await poll { harness.controller.position == 42 }
        harness.controller.next()
        await poll { harness.controller.phase == .paused }
        await poll { harness.engine.pauseCount == 1 }
        #expect(harness.controller.queue.currentIndex == 0)
        #expect(harness.controller.position == 42)
        #expect(harness.engine.pauseCount == 1)
    }

    /// Checks skipped songs have their acquisitions abandoned when no longer needed.
    @MainActor
    @Test func skippedAcquisitionIsAbandoned() async throws {
        let abandonIDs = Locked<[String]>([])
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_a" || id == "tr_b" {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                let id = requestID(request) ?? ""
                return acquireResponse(
                    ["{\"id\":\"ac_\(id)\",\"targetId\":\"\(id)\",\"state\":\"searching\"}"]
                )
            }
            if request.path.hasSuffix("/rest/hsAbandonAcquisition") {
                if let id = request.formValues.first(where: { $0.name == "id" })?.value {
                    abandonIDs.update { $0.append(id) }
                }
                return envelope("")
            }
            return envelope("")
        }
        defer { harness.shutdown() }

        let songs = [
            Song(id: "tr_a", title: "A", artists: [], duration: 120, availability: .remote),
            Song(id: "tr_b", title: "B", artists: [], duration: 120, availability: .remote),
            Song(id: "tr_c", title: "C", artists: [], duration: 120, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll {
            if case .waiting(let acquisition) = harness.controller.phase {
                return acquisition.id == "ac_tr_a"
            }
            return false
        }
        harness.controller.play(songs, startingAt: 2)
        await poll { abandonIDs.get() == ["ac_tr_a"] }
        let paths = harness.server.requests.map(\.path)
        #expect(abandonIDs.get() == ["ac_tr_a"], "paths: \(paths)")
        await poll { harness.engine.loadRecords.count == 1 }
    }

    /// Checks an acquisition for the next queue song is not abandoned.
    @MainActor
    @Test func nextQueuedAcquisitionIsNotAbandoned() async throws {
        let abandonRequests = Locked(0)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_b" {
                    return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
                }
                return songResponse(id: id, contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                let id = requestID(request) ?? ""
                return acquireResponse(
                    ["{\"id\":\"ac_\(id)\",\"targetId\":\"\(id)\",\"state\":\"searching\"}"]
                )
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

        let songs = [
            Song(id: "tr_a", title: "A", artists: [], duration: 120, availability: .local),
            Song(id: "tr_b", title: "B", artists: [], duration: 120, availability: .local),
            Song(id: "tr_c", title: "C", artists: [], duration: 120, availability: .remote),
        ]
        harness.controller.play(songs, startingAt: 2)
        await poll {
            if case .waiting(let acquisition) = harness.controller.phase {
                return acquisition.id == "ac_tr_c"
            }
            return false
        }
        harness.controller.play(songs, startingAt: 1)
        await poll { harness.engine.loadRecords.count == 1 }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(abandonRequests.get() == 0)
    }

    /// Checks a second controller gets its own session and engine event streams.
    @MainActor
    @Test func freshEventStreamBelongsToNewController() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
        let rest = RestClient(connection: connection, http: harness.client)
        let native = NativeAPI(connection: connection, http: harness.client)
        let mediaDirectory = MediaDirectory(accountID: "second", cachesDirectory: harness.directory)
        try mediaDirectory.prepare()
        let media = FakeMediaPublisher()
        let library = LibraryStore(
            accountID: "second",
            supportDirectory: harness.directory,
            log: HSLog { _, _ in }
        )
        let second = PlaybackController(
            engine: harness.engine,
            session: harness.session,
            media: media,
            rest: rest,
            native: native,
            canAcquire: true,
            mediaDirectory: mediaDirectory,
            library: library,
            songFiles: SongFiles(accountID: "second", cachesDirectory: harness.directory, supportDirectory: harness.directory, library: library),
            http: harness.client,
            clock: harness.clock
        )
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        second.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { second.phase == .playing }
        harness.session.emit(.outputLost)
        await poll { second.phase == .paused }
        #expect(second.phase == .paused)
    }

    // MARK: - Switching to a better file

    /// The upgrade event for a growing stream looks the song up and hands the stored file to the engine with the shift.
    /// The quality label waits for the engine to report that the better file is heard.
    @MainActor
    @Test func upgradeSwitchesAGrowingStreamToTheStoredFileOnceHeard() async throws {
        let stored = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_1", stored.get() {
                    return songResponse(id: id, contentType: "audio/flac", suffix: "flac", duration: 180)
                }
                return songResponse(id: id, contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_1","state":"downloading","percent":10,"progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Growing", artists: [], duration: 180, availability: .acquiring)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(5, received: 30), token: load.item.token)
        await poll { harness.controller.received == 30 }
        #expect(harness.controller.isGrowingStream)

        stored.set(true)
        harness.controller.apply(.trackUpgraded(songID: "tr_1", shift: -0.25, contentType: "audio/flac"))
        await poll { harness.engine.replaceCalls.count == 1 }
        let call = try #require(harness.engine.replaceCalls.first)
        #expect(call.shift == -0.25)
        #expect(call.item.token == load.item.token)
        #expect(call.item.contentType == "audio/flac")
        #expect(call.item.timeBase == 0)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(harness.controller.file == nil, "the quality label appeared before the better file was heard")
        #expect(harness.controller.isGrowingStream)

        harness.engine.emit(.replaced, token: load.item.token)
        await poll { harness.controller.file != nil }
        #expect(harness.controller.file?.quality?.format == "flac")
        #expect(!harness.controller.isGrowingStream)
        #expect(harness.controller.received == nil)
        #expect(harness.controller.phase == .playing)
        #expect(harness.engine.replaceCalls.count == 1, "the same upgrade was applied twice")
        #expect(harness.media.lastState?.song.id == "tr_1")
    }

    /// A better file that would still need a transcode is not switched to.
    @MainActor
    @Test func upgradeToATranscodedFileLeavesTheGrowingStream() async throws {
        let stored = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_1", stored.get() {
                    return songResponse(id: id, contentType: "audio/wavpack", suffix: "wv", duration: 180)
                }
                return songResponse(id: id, contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_1","state":"downloading","percent":10,"progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Growing", artists: [], duration: 180, availability: .acquiring)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        let lookupsBefore = harness.server.requests.filter { $0.path.hasSuffix("/rest/getSong") }.count

        stored.set(true)
        harness.controller.apply(.trackUpgraded(songID: "tr_1", shift: 0, contentType: "audio/wavpack"))
        await poll {
            harness.server.requests.filter { $0.path.hasSuffix("/rest/getSong") }.count > lookupsBefore
        }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(harness.engine.replaceCalls.isEmpty)
        #expect(harness.controller.isGrowingStream)
        #expect(harness.controller.phase == .playing)
    }

    /// The same path serves a stored song the server upgrades to another raw file.
    @MainActor
    @Test func upgradeOfThePlayingStoredSongSwitchesToTheBetterFile() async throws {
        let upgraded = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if upgraded.get() {
                    return songResponse(id: id, contentType: "audio/mpeg", suffix: "mp3")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        #expect(harness.controller.file?.quality?.format == "flac")

        upgraded.set(true)
        harness.controller.apply(.trackUpgraded(songID: "tr_1", shift: 0, contentType: "audio/mpeg"))
        await poll { harness.engine.replaceCalls.count == 1 }
        let call = try #require(harness.engine.replaceCalls.first)
        #expect(call.item.token == load.item.token)
        #expect(call.item.contentType == "audio/mpeg")
        #expect(harness.controller.file?.quality?.format == "flac", "the label changed before the better file was heard")

        harness.engine.emit(.replaced, token: load.item.token)
        await poll { harness.controller.file?.quality?.format == "mp3" }
        #expect(harness.controller.phase == .playing)
    }

    /// An upgrade of a song that is not the current one leaves playback alone.
    @MainActor
    @Test func upgradeOfAnotherSongLeavesPlaybackAlone() async throws {
        let stored = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_1", stored.get() {
                    return songResponse(id: id, contentType: "audio/flac", suffix: "flac", duration: 180)
                }
                return songResponse(id: id, contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_1","state":"downloading","percent":10,"progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Growing", artists: [], duration: 180, availability: .acquiring)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        let lookupsBefore = harness.server.requests.filter { $0.path.hasSuffix("/rest/getSong") }.count

        stored.set(true)
        harness.controller.apply(.trackUpgraded(songID: "tr_other", shift: 0, contentType: "audio/flac"))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(harness.engine.replaceCalls.isEmpty)
        let lookupsAfter = harness.server.requests.filter { $0.path.hasSuffix("/rest/getSong") }.count
        #expect(lookupsAfter == lookupsBefore, "another song's upgrade looked the current song up")
    }

    /// The same stored file the song already plays is not loaded again with the unused alignment of its quick copy.
    @MainActor
    @Test func upgradeOfTheFileAlreadyLoadedIsIgnored() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        let lookupsBefore = harness.server.requests.filter { $0.path.hasSuffix("/rest/getSong") }.count

        harness.controller.apply(.trackUpgraded(songID: "tr_1", shift: -0.25, contentType: "audio/flac"))
        await poll {
            harness.server.requests.filter { $0.path.hasSuffix("/rest/getSong") }.count > lookupsBefore
        }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(harness.engine.replaceCalls.isEmpty)
        #expect(harness.controller.file?.quality?.format == "flac")
    }

    /// When a growing stream ends before its better file arrives, the stored file resumes at the shifted position.
    @MainActor
    @Test func earlyEndOfTheGrowingStreamResumesAtTheShiftedPosition() async throws {
        let stored = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_1", stored.get() {
                    return songResponse(id: id, contentType: "audio/flac", suffix: "flac", duration: 180)
                }
                return songResponse(id: id, contentType: "", suffix: "")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_1","state":"downloading","percent":10,"progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Growing", artists: [], duration: 180, availability: .acquiring)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(10, received: 30), token: load.item.token)
        await poll { harness.controller.position == 10 }

        stored.set(true)
        harness.controller.apply(.trackUpgraded(songID: "tr_1", shift: -0.25, contentType: "audio/flac"))
        await poll { harness.engine.replaceCalls.count == 1 }

        // The quick copy ends early, before the better file took over.
        harness.engine.emit(.ended, token: load.item.token)
        await poll { harness.engine.loadRecords.count == 2 }
        let reload = try #require(harness.engine.loadRecords.last)
        #expect(reload.item.contentType == "audio/flac")
        #expect(abs(reload.position - 9.75) < 0.001)
        #expect(harness.controller.file?.quality?.format == "flac")
    }

    /// An upgrade of the prepared next song withdraws it and prepares it again from the new file.
    @MainActor
    @Test func upgradeOfThePreparedNextSongPreparesItAgain() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        let songs = [
            Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local),
            Song(id: "tr_2", title: "Two", artists: [], duration: 100, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(90, received: nil), token: first.item.token)
        await poll { harness.engine.nextCalls.count == 1 }
        let prepared = try #require(harness.engine.nextCalls.first ?? nil)

        harness.controller.apply(.trackUpgraded(songID: "tr_2", shift: 0, contentType: "audio/flac"))
        await poll { harness.engine.nextCalls.count >= 3 }
        let calls = harness.engine.nextCalls
        #expect(calls[0]?.token == 2)
        #expect(calls[1] == nil, "the prepared song was not withdrawn")
        #expect(calls[2]?.token == 3)
        #expect(calls[2]?.contentType == "audio/flac")
        #expect(prepared.token == 2)
        #expect(harness.engine.replaceCalls.isEmpty)
    }

    /// A replacement that has not arrived before the engine starts the next song is ignored when it is reported late.
    @MainActor
    @Test func nextSongDuringTheReplacementIgnoresItsLateReport() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_2" {
                    return songResponse(id: id, contentType: "audio/mpeg", suffix: "mp3", duration: 100)
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac", duration: 120)
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let songs = [
            Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local),
            Song(id: "tr_2", title: "Two", artists: [], duration: 100, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(90, received: nil), token: first.item.token)
        await poll { harness.engine.nextCalls.count == 1 }
        let prepared = try #require(harness.engine.nextCalls.first ?? nil)

        harness.controller.apply(.trackUpgraded(songID: "tr_1", shift: 0, contentType: "audio/flac"))
        await poll { harness.engine.replaceCalls.count == 1 }

        harness.engine.emit(.advanced, token: prepared.token)
        await poll { harness.controller.queue.currentIndex == 1 }
        #expect(harness.controller.file?.quality?.format == "mp3")

        harness.engine.emit(.replaced, token: first.item.token)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(harness.controller.queue.currentIndex == 1)
        #expect(harness.controller.file?.quality?.format == "mp3")
        #expect(harness.controller.phase == .playing)
        #expect(harness.media.lastState?.song.id == "tr_2")
    }

    // MARK: - Songs kept on the phone

    /// A kept song starts from its file without the server, and a reset of the media services opens that file again.
    @MainActor
    @Test func keptSongPlaysAndSurvivesServicesResetWithoutTheServer() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return StubResponse(status: 503)
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        _ = try await keepSong("tr_1", in: harness)
        let song = Song(id: "tr_1", title: "Kept", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        #expect(first.item.source is FileSource)
        #expect(first.item.contentType == "audio/flac")
        #expect(first.item.timeBase == 0)
        #expect(first.position == 0)
        #expect(harness.controller.isKept)
        #expect(harness.controller.file?.suffix == "flac")

        // The server cannot be asked: playback goes on with the kept file.
        await poll { harness.server.requests.contains { $0.path.hasSuffix("/rest/getSong") } }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(harness.controller.phase == .buffering)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        #expect(!harness.server.requests.contains { $0.path.hasSuffix("/rest/stream") })

        harness.session.emit(.servicesReset)
        await poll { harness.engine.loadRecords.count == 2 }
        let second = try #require(harness.engine.loadRecords.last)
        #expect(second.item.source is FileSource)
        #expect(second.item.contentType == "audio/flac")
        #expect(harness.controller.isKept)
        #expect(harness.engine.resetCount == 1)
        #expect(!harness.server.requests.contains { $0.path.hasSuffix("/rest/stream") })
        #expect(harness.library.keptSong(songID: "tr_1") != nil)
    }

    /// A kept copy that no longer matches the server's stored file is removed while it plays on.
    @MainActor
    @Test func changedStoredFileRemovesTheKeptCopy() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        let changed = StoredFile(contentType: "audio/flac", suffix: "flac", size: 999, duration: 120)
        _ = try await keepSong("tr_1", in: harness, file: changed)
        let song = Song(id: "tr_1", title: "Kept", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        #expect(load.item.source is FileSource)

        await poll { harness.library.keptSong(songID: "tr_1") == nil }
        #expect(harness.library.keptSong(songID: "tr_1") == nil, "the stale copy was not removed")
        #expect(harness.engine.loadRecords.count == 1, "the change reloaded the song")
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        #expect(harness.controller.phase == .playing)
    }

    /// A kept file that cannot be decoded is removed and the song plays from the server instead.
    @MainActor
    @Test func undecodableKeptCopyFallsBackToTheServer() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        _ = try await keepSong("tr_1", in: harness)
        let originalName = try #require(harness.library.keptSong(songID: "tr_1")).fileName
        let song = Song(id: "tr_1", title: "Kept", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        #expect(load.item.source is FileSource)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(20, received: nil), token: load.item.token)
        await poll { harness.controller.position == 20 }

        harness.engine.emit(.failed(.decoding), token: load.item.token)
        await poll { harness.engine.loadRecords.count == 2 }
        let retry = try #require(harness.engine.loadRecords.last)
        #expect(!(retry.item.source is FileSource))
        #expect(retry.item.contentType == "audio/flac")
        #expect(retry.position == 20)
        #expect(!harness.controller.isKept)
        await poll { harness.library.keptSong(songID: "tr_1")?.fileName != originalName }
        #expect(harness.library.keptSong(songID: "tr_1")?.fileName != originalName, "the undecodable copy was not removed")
        await poll { harness.server.requests.contains { $0.path.hasSuffix("/rest/stream") } }
        #expect(harness.server.requests.contains { $0.path.hasSuffix("/rest/stream") })
    }

    /// A kept transcode plays from the phone, and a broken one is fetched again as a transcode at the same place.
    @MainActor
    @Test func keptTranscodeFallsBackToATranscode() async throws {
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
        let file = StoredFile(contentType: "audio/wavpack", suffix: "wv", size: 12345, duration: 120)
        _ = try await keepSong("tr_1", in: harness, file: file, isTranscode: true)
        let originalName = try #require(harness.library.keptSong(songID: "tr_1")).fileName
        let song = Song(id: "tr_1", title: "Packed", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        #expect(load.item.source is FileSource)
        #expect(load.item.contentType == "audio/ogg")
        #expect(harness.controller.file?.suffix == "wv", "the quality label must name the stored format")
        #expect(harness.controller.isKept)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(12, received: nil), token: load.item.token)
        await poll { harness.controller.position == 12 }

        harness.engine.emit(.failed(.decoding), token: load.item.token)
        await poll { harness.engine.loadRecords.count == 2 }
        let retry = try #require(harness.engine.loadRecords.last)
        #expect(!(retry.item.source is FileSource))
        #expect(retry.item.contentType == "audio/ogg")
        #expect(retry.item.timeBase == 12)
        #expect(!harness.controller.isKept)
        await poll { harness.library.keptSong(songID: "tr_1")?.fileName != originalName }
        await poll { harness.server.requests.contains { $0.path.hasSuffix("/rest/stream") } }
        let stream = try #require(harness.server.requests.last { $0.path.hasSuffix("/rest/stream") })
        #expect(stream.queryValue("format") == "opus")
    }

    /// The next song kept on the phone is prepared from its file without waiting for the server.
    @MainActor
    @Test func keptNextSongIsPreparedFromTheCache() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        _ = try await keepSong("tr_2", in: harness)
        let songs = [
            Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local),
            Song(id: "tr_2", title: "Two", artists: [], duration: 100, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(90, received: nil), token: first.item.token)
        await poll { harness.engine.nextCalls.count == 1 }
        let prepared = try #require(harness.engine.nextCalls.first ?? nil)
        #expect(prepared.source is FileSource)
        #expect(prepared.contentType == "audio/flac")
        #expect(prepared.token != first.item.token)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(harness.library.keptSong(songID: "tr_2") != nil, "the matching kept copy was removed")
    }

    /// An upgrade event removes a song's kept copy, even when another song plays.
    @MainActor
    @Test func upgradeRemovesTheKeptCopy() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        _ = try await keepSong("tr_2", in: harness)
        let song = Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let load = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: load.item.token)
        await poll { harness.controller.phase == .playing }

        harness.controller.apply(.trackUpgraded(songID: "tr_2", shift: 0, contentType: "audio/flac"))
        await poll { harness.library.keptSong(songID: "tr_2") == nil }
        #expect(harness.library.keptSong(songID: "tr_2") == nil)
    }

    /// Picking a kept song while another plays starts it at once without asking whether it exists.
    @MainActor
    @Test func pickStartsWithAKeptSongWhileBusy() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: requestID(request) ?? "", contentType: "audio/flac", suffix: "flac", duration: 120)
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        _ = try await keepSong("tr_kept", in: harness)
        let playing = Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local)
        harness.controller.play([playing], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }

        let kept = Song(id: "tr_kept", title: "Kept", artists: [], duration: 120, availability: .remote)
        let outcome = await harness.controller.pick([kept], startingAt: 0, shuffled: false, source: nil)
        if case .started = outcome {
        } else {
            Issue.record("the kept song did not start: \(outcome)")
        }
        await poll { harness.engine.loadRecords.count == 2 }
        let second = try #require(harness.engine.loadRecords.last)
        #expect(second.item.source is FileSource)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_kept"])
    }

    /// A downloaded file is kept once every byte arrived.
    @MainActor
    @Test func finishedDownloadIsKept() async throws {
        let audio = Data((0..<12345).map { UInt8(truncatingIfNeeded: $0) })
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: requestID(request) ?? "", contentType: "audio/flac", suffix: "flac", duration: 120)
            }
            if request.path.hasSuffix("/rest/stream") {
                return StubResponse.data(audio, status: 206, headers: [
                    "Content-Type": "audio/flac",
                    "Content-Range": "bytes 0-\(audio.count - 1)/\(audio.count)",
                    "ETag": "\"v1\"",
                    "Accept-Ranges": "bytes",
                ])
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.library.keptSong(songID: "tr_1") != nil }
        let row = try #require(harness.library.keptSong(songID: "tr_1"))
        #expect(row.byteCount == Int64(audio.count))
        #expect(!row.isTranscode)
        #expect(row.file.suffix == "flac")
        #expect(FileManager.default.fileExists(atPath: harness.songFiles.directory.appendingPathComponent(row.fileName).path))
    }

    /// A download that never finished is not kept.
    @MainActor
    @Test func incompleteDownloadIsNotKept() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: requestID(request) ?? "", contentType: "audio/flac", suffix: "flac", duration: 120)
            }
            if request.path.hasSuffix("/rest/stream") {
                let range = request.header("range") ?? ""
                if range.hasPrefix("bytes=0-") {
                    return StubResponse.data(Data(count: 6000), status: 206, headers: [
                        "Content-Type": "audio/flac",
                        "Content-Range": "bytes 0-5999/12345",
                        "ETag": "\"v1\"",
                        "Accept-Ranges": "bytes",
                    ])
                }
                return StubResponse(status: 503)
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "Stored", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll {
            harness.server.requests.filter { $0.path.hasSuffix("/rest/stream") }.count >= 2
        }
        try? await Task.sleep(for: .milliseconds(120))
        #expect(harness.library.keptSong(songID: "tr_1") == nil)
    }

    // MARK: - Prepared next song

    /// A form value of a request, when present.
    private func formValue(_ request: StubRequest, _ name: String) -> String? {
        request.formValues.first { $0.name == name }?.value
    }

    /// Puts a file for a song in the harness's songs folder, as if it had played before.
    ///
    /// - Parameters:
    ///   - songID: The song's client id.
    ///   - harness: The test harness.
    ///   - file: The stored file the kept copy stands for; the stub's own by default.
    ///   - isTranscode: Whether the kept file is a transcode.
    /// - Returns: The kept file's URL.
    @discardableResult
    private func keepSong(
        _ songID: String,
        in harness: PlaybackHarness,
        file: StoredFile? = nil,
        isTranscode: Bool = false
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: harness.songFiles.directory, withIntermediateDirectories: true)
        let url = harness.songFiles.directory.appendingPathComponent(UUID().uuidString.lowercased())
        try Data(count: 4096).write(to: url)
        let stored = file ?? StoredFile(contentType: "audio/flac", suffix: "flac", size: 12345, duration: 120)
        await harness.songFiles.keep(linkedFile: url, songID: songID, file: stored, isTranscode: isTranscode)
        return url
    }

    /// A stub handler answering stored-file lookups, streams and the reporting endpoints for any song id.
    private func storedSongsHandler() -> @Sendable (StubRequest) -> StubResponse {
        { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(
                    id: requestID(request) ?? "",
                    contentType: "audio/flac",
                    suffix: "flac"
                )
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
    }

    /// An optimistic change reaches every copy of the song in the queue.
    @MainActor
    @Test func applyChangeUpdatesEveryQueueCopy() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        let songs = [
            Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local, inLibrary: true),
            Song(id: "tr_2", title: "Two", artists: [], duration: 100, availability: .local, inLibrary: true),
            Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local, inLibrary: true),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        harness.controller.apply(EntityChange(id: "tr_1", feedback: Feedback(isLiked: true), inLibrary: false))
        #expect(harness.controller.queue.entries[0].song.feedback.isLiked)
        #expect(harness.controller.queue.entries[2].song.feedback.isLiked)
        #expect(!harness.controller.queue.entries[0].song.inLibrary)
        #expect(!harness.controller.queue.entries[1].song.feedback.isLiked)
        #expect(harness.controller.queue.entries[1].song.inLibrary)
    }

    /// The next song is prepared at 30 seconds left and not at 31.
    @MainActor
    @Test func preparesTheNextSongThirtySecondsBeforeTheEnd() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        let songs = [
            Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local),
            Song(id: "tr_2", title: "Two", artists: [], duration: 100, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }

        harness.engine.emit(.position(89, received: nil), token: first.item.token)
        await poll { harness.controller.position == 89 }
        try? await Task.sleep(for: .milliseconds(120))
        #expect(harness.engine.nextCalls.isEmpty)

        harness.engine.emit(.position(90, received: nil), token: first.item.token)
        await poll { harness.engine.nextCalls.count == 1 }
        let prepared = try #require(harness.engine.nextCalls.first ?? nil)
        #expect(prepared.token == 2)
        #expect(prepared.contentType == "audio/flac")
        #expect(prepared.timeBase == 0)
        #expect(harness.controller.phase == .playing)
        #expect(harness.controller.queue.currentIndex == 0)
    }

    /// A growing stream prepares nothing, because it may be cut off.
    @MainActor
    @Test func growingStreamPreparesNothing() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_g" {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/hsAcquire") {
                return acquireResponse([
                    #"{"id":"ac_g","targetId":"tr_g","state":"downloading","progressive":true}"#,
                ])
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let songs = [
            Song(id: "tr_g", title: "Growing", artists: [], duration: 181, availability: .acquiring),
            Song(id: "tr_next", title: "Next", artists: [], duration: 120, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(170, received: 171), token: first.item.token)
        await poll { harness.controller.position == 170 }
        try? await Task.sleep(for: .milliseconds(120))
        #expect(harness.engine.nextCalls.isEmpty)
    }

    /// The engine moving to the prepared song counts the first play once and starts reporting the second song.
    @MainActor
    @Test func preparedAdvanceReportsTheNewSong() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        let songs = [
            Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local),
            Song(id: "tr_2", title: "Two", artists: [], duration: 100, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(90, received: nil), token: first.item.token)
        await poll { harness.engine.nextCalls.count == 1 }
        let prepared = try #require(harness.engine.nextCalls.last ?? nil)
        await poll {
            harness.server.requests.contains {
                $0.path.hasSuffix("/rest/scrobble") && requestID($0) == "tr_1"
                    && self.formValue($0, "submission") == "true"
            }
        }

        harness.engine.emit(.advanced, token: prepared.token)
        await poll { harness.controller.queue.currentIndex == 1 }
        #expect(harness.controller.position == 0)
        #expect(harness.controller.phase == .playing)
        #expect(harness.media.lastState?.song.id == "tr_2")
        await poll {
            harness.server.requests.contains {
                $0.path.hasSuffix("/rest/reportPlayback") && self.formValue($0, "mediaId") == "tr_2"
                    && self.formValue($0, "state") == "playing"
            }
        }
        let countedFirst = harness.server.requests.filter {
            $0.path.hasSuffix("/rest/scrobble") && requestID($0) == "tr_1"
                && self.formValue($0, "submission") == "true"
        }
        #expect(countedFirst.count == 1)
        let stoppedFirst = harness.server.requests.filter {
            $0.path.hasSuffix("/rest/reportPlayback") && self.formValue($0, "mediaId") == "tr_1"
                && self.formValue($0, "state") == "stopped"
        }
        #expect(!stoppedFirst.isEmpty)

        harness.engine.emit(.position(50, received: nil), token: prepared.token)
        await poll {
            harness.server.requests.contains {
                $0.path.hasSuffix("/rest/scrobble") && requestID($0) == "tr_2"
                    && self.formValue($0, "submission") == "true"
            }
        }
    }

    /// An advance to a song withdrawn while the queue changed is handled as the end of the current song.
    @MainActor
    @Test func advancedToWithdrawnSongActsAsEnded() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        let songs = [
            Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local),
            Song(id: "tr_2", title: "Two", artists: [], duration: 100, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(90, received: nil), token: first.item.token)
        await poll { harness.engine.nextCalls.count == 1 }
        let prepared = try #require(harness.engine.nextCalls.last ?? nil)

        // Changing the play order withdraws the prepared song and prepares another one.
        harness.controller.setRepeatMode(.all)
        await poll { harness.engine.nextCalls.count >= 3 }
        #expect(harness.engine.nextCalls[1] == nil)

        // The engine already moved on to the withdrawn song before the removal reached it.
        harness.engine.emit(.advanced, token: prepared.token)
        await poll { harness.controller.queue.currentIndex == 1 }
        await poll { harness.engine.loadRecords.count == 2 }
        #expect(harness.controller.position == 0)
        #expect(harness.media.lastState?.song.id == "tr_2")
    }

    /// Repeat One prepares the same song again and plays it from its start when the engine advances.
    @MainActor
    @Test func repeatOnePreparesTheSameSongAgain() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        let song = Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local)
        harness.controller.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.controller.setRepeatMode(.one)
        harness.engine.emit(.position(90, received: nil), token: first.item.token)
        await poll { harness.engine.nextCalls.count == 1 }
        let prepared = try #require(harness.engine.nextCalls.last ?? nil)

        harness.engine.emit(.advanced, token: prepared.token)
        await poll { harness.controller.position == 0 }
        #expect(harness.controller.queue.currentIndex == 0)
        #expect(harness.controller.phase == .playing)
        #expect(harness.controller.duration == 120)
        #expect(harness.media.lastState?.song.id == "tr_1")
    }

    /// A catalog song that becomes stored while the current song plays is still prepared.
    @MainActor
    @Test func upcomingCatalogSongBecomesStoredAndIsPrepared() async throws {
        let stored = Locked(false)
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                let id = requestID(request) ?? ""
                if id == "tr_2", !stored.get() {
                    return songResponse(id: id, contentType: "", suffix: "")
                }
                return songResponse(id: id, contentType: "audio/flac", suffix: "flac")
            }
            if request.path.hasSuffix("/rest/stream") {
                return audioResponse()
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let songs = [
            Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local),
            Song(id: "tr_2", title: "Two", artists: [], duration: 100, availability: .remote),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(95, received: nil), token: first.item.token)
        await poll { harness.controller.position == 95 }
        try? await Task.sleep(for: .milliseconds(120))
        #expect(harness.engine.nextCalls.isEmpty)
        let lookupsBefore = harness.server.requests.filter {
            $0.path.hasSuffix("/rest/getSong") && requestID($0) == "tr_2"
        }.count
        harness.engine.emit(.position(96, received: nil), token: first.item.token)
        await poll { harness.controller.position == 96 }
        harness.engine.emit(.position(97, received: nil), token: first.item.token)
        await poll { harness.controller.position == 97 }
        try? await Task.sleep(for: .milliseconds(120))
        let lookupsAfter = harness.server.requests.filter {
            $0.path.hasSuffix("/rest/getSong") && requestID($0) == "tr_2"
        }.count
        #expect(lookupsAfter == lookupsBefore, "the next song was looked up again while it is not stored")

        stored.set(true)
        harness.controller.apply(.trackAvailability(songID: "tr_2", availability: .local))
        await poll { harness.engine.nextCalls.count == 1 }
        let prepared = try #require(harness.engine.nextCalls.last ?? nil)
        #expect(prepared.contentType == "audio/flac")
        #expect(prepared.token != first.item.token)
    }

    /// The engine moving to a prepared song while paused keeps it paused and reports nothing as playing.
    @MainActor
    @Test func preparedAdvanceWhilePausedReportsNothing() async throws {
        let harness = try PlaybackHarness(handler: storedSongsHandler())
        defer { harness.shutdown() }
        let songs = [
            Song(id: "tr_1", title: "One", artists: [], duration: 120, availability: .local),
            Song(id: "tr_2", title: "Two", artists: [], duration: 100, availability: .local),
        ]
        harness.controller.play(songs, startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let first = try #require(harness.engine.loadRecords.first)
        harness.engine.emit(.playing, token: first.item.token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(90, received: nil), token: first.item.token)
        await poll { harness.engine.nextCalls.count == 1 }
        let prepared = try #require(harness.engine.nextCalls.last ?? nil)

        harness.controller.pause()
        await poll { harness.controller.phase == .paused }
        harness.engine.emit(.advanced, token: prepared.token)
        await poll { harness.controller.queue.currentIndex == 1 }
        #expect(harness.controller.phase == .paused)
        try? await Task.sleep(for: .milliseconds(120))
        let playingReports = harness.server.requests.filter {
            $0.path.hasSuffix("/rest/reportPlayback") && self.formValue($0, "mediaId") == "tr_2"
                && self.formValue($0, "state") == "playing"
        }
        #expect(playingReports.isEmpty, "the paused song was reported as playing")
    }
}

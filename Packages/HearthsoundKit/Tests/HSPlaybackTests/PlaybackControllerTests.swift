// SPDX-License-Identifier: MPL-2.0
// PlaybackControllerTests: stored and catalog songs, growing streams, skips,
// recovery, seeking, session interruptions and output loss.
import Foundation
import HSEvents
import HSModel
import HSPlayback
import HSRestAPI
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
        #expect(harness.controller.quality?.format == "flac")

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

        harness.controller.play()
        await poll { harness.controller.phase == .playing }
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
        #expect(harness.controller.quality?.format == "flac")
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
}

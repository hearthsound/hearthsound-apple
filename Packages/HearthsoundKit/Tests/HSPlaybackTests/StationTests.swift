// SPDX-License-Identifier: MPL-2.0
// StationTests: starting a station, waiting for songs, refills, queue edits, repeat and restoring.
import Foundation
import HSNativeAPI
import HSModel
import HSPlayback
import HSRestAPI
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// One queue item as the radio endpoints send it.
private func queueItemJSON(_ id: String, availability: String = "local") -> String {
    "{\"id\":\"\(id)\",\"title\":\"Song \(id)\",\"artist\":\"Artist\",\"artistId\":\"ar_1\","
        + "\"album\":\"Album\",\"albumId\":\"al_1\",\"duration\":5,\"coverArt\":\"al_1\","
        + "\"availability\":\"\(availability)\",\"liked\":false,\"disliked\":false}"
}

/// A successful radio start answer.
private func radioStart(
    id: String = "rs_1",
    title: String = "Test Radio",
    kind: String = "track",
    seedId: String? = "tr_1",
    items: [String]
) -> StubResponse {
    let seed = seedId.map { "\"\($0)\"" } ?? "null"
    let body = "{\"id\":\"\(id)\",\"kind\":\"\(kind)\",\"title\":\"\(title)\",\"seedId\":\(seed),"
        + "\"genre\":null,\"items\":[\(items.joined(separator: ","))]}"
    return StubResponse.data(Data(body.utf8), status: 200, headers: ["Content-Type": "application/json"])
}

/// A radio next-batch answer.
private func radioBatch(_ items: [String]) -> StubResponse {
    StubResponse.data(
        Data("{\"items\":[\(items.joined(separator: ","))]}".utf8),
        status: 200,
        headers: ["Content-Type": "application/json"]
    )
}

/// A problem answer such as a 404 or a 503.
private func problem(_ status: Int, _ code: String) -> StubResponse {
    let body = "{\"type\":\"https://hearthsound.app/problems/\(code)\",\"title\":\"Error\","
        + "\"status\":\(status),\"code\":\"\(code)\"}"
    return StubResponse.data(
        Data(body.utf8),
        status: status,
        headers: ["Content-Type": "application/problem+json"]
    )
}

/// The same answer sent after a delay, so a request stays in flight while the test acts.
private func delayed(_ response: StubResponse, by delay: Duration) -> StubResponse {
    guard case .data(let data) = response.body else { return response }
    return StubResponse.chunks(
        [.init(data, delay: delay)],
        status: response.status,
        headers: response.headers
    )
}

/// A song for a queue that is not part of a station.
private func plainSong(_ id: String) -> Song {
    Song(id: id, title: "Song \(id)", artists: [], duration: 120, availability: .local)
}

/// What the station stub answers and what it was asked.
private final class StationPlan: @unchecked Sendable {
    var startReply: StubResponse?
    /// Answers for the next start requests, in order, before `startReply` is used.
    var startReplies: [StubResponse] = []
    var startDelay: Duration?
    var batches: [StubResponse] = []
    /// Held by the next track request until the test signals it, when set.
    var gate: DispatchSemaphore?
}

/// The radio and stored-song stub handler of the station tests.
private final class StationStub: @unchecked Sendable {
    let plan = Locked(StationPlan())
    let startBodies = Locked<[[String: Any]]>([])
    let trackBodies = Locked<[[String: Any]]>([])

    /// The stub handler.
    var handler: @Sendable (StubRequest) -> StubResponse {
        { [self] request in
            if request.path.hasSuffix("/api/v1/radio") {
                if let body = Self.jsonBody(request) {
                    startBodies.update { $0.append(body) }
                }
                let (reply, delay) = plan.update { plan -> (StubResponse?, Duration?) in
                    if !plan.startReplies.isEmpty {
                        return (plan.startReplies.removeFirst(), plan.startDelay)
                    }
                    return (plan.startReply, plan.startDelay)
                }
                guard let reply else { return radioBatch([]) }
                if let delay { return delayed(reply, by: delay) }
                return reply
            }
            if request.path.contains("/api/v1/radio/"), request.path.hasSuffix("/tracks") {
                if let body = Self.jsonBody(request) {
                    trackBodies.update { $0.append(body) }
                }
                let (reply, gate) = plan.update { plan -> (StubResponse, DispatchSemaphore?) in
                    let gate = plan.gate
                    plan.gate = nil
                    let reply = plan.batches.isEmpty ? radioBatch([]) : plan.batches.removeFirst()
                    return (reply, gate)
                }
                gate?.wait()
                return reply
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

    /// Decodes a JSON request body.
    ///
    /// - Parameter request: The request.
    /// - Returns: The decoded object, when the body is a JSON object.
    private static func jsonBody(_ request: StubRequest) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]
    }
}

/// Builds a second controller that restores the queue the harness's library holds.
///
/// - Parameter harness: The harness whose library and server it shares.
/// - Returns: The fresh controller and its engine.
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

/// The station player: start, refills, waiting, queue edits, repeat and restore.
@Suite("Stations")
struct StationTests {
    /// Starting a station refills at once when fewer than five station entries
    /// follow the current one, excluding every queue id; the new songs stay hidden.
    @MainActor
    @Test func refillsAtFewerThanLookaheadWithQueueExcluded() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        let batchIDs = (1...10).map { "tr_b\($0)" }
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.batches = [radioBatch(batchIDs.map { queueItemJSON($0) })]
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }

        let error = await harness.controller.startStation(.track("tr_1"))
        #expect(error == nil)
        await poll { stub.trackBodies.get().count == 1 }
        await poll { harness.controller.queue.entries.count == 15 }

        let body = try #require(stub.trackBodies.get().first)
        #expect(body["count"] as? Int == 10)
        #expect(body["exclude"] as? [String] == startIDs)
        let entries = harness.controller.queue.entries
        #expect(entries[0].isHidden == false)
        #expect(entries.dropFirst().allSatisfy { $0.isHidden })
        #expect(harness.controller.queue.visibleCount == 1)
        #expect(harness.controller.station?.title == "Test Radio")
        #expect(harness.controller.station?.seed == .track("tr_1"))
        #expect(harness.controller.isStationPlaying)
        #expect(harness.controller.stationNote == .playing)
        #expect(harness.controller.allowsShuffle == false)
        #expect(harness.controller.allowsRepeatAll == false)
    }

    /// Next past the last loaded song waits in the finding phase and plays the
    /// song the late refill brings.
    @MainActor
    @Test func nextPastLastSongWaitsThenPlays() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        let firstBatch = (1...5).map { "tr_b\($0)" }
        let gate = DispatchSemaphore(value: 0)
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.batches = [radioBatch(firstBatch.map { queueItemJSON($0) })]
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }
        defer { gate.signal() }

        _ = await harness.controller.startStation(.track("tr_1"))
        await poll { harness.controller.queue.entries.count == 10 }
        let last = try #require(harness.controller.queue.entries.last)
        stub.plan.update { plan in
            plan.batches = [radioBatch([queueItemJSON("tr_n1")])]
            plan.gate = gate
        }
        harness.controller.jump(to: last.id)
        await poll { stub.trackBodies.get().count == 2 }
        await poll { harness.engine.loadRecords.count == 2 }
        harness.controller.next()
        await poll { harness.controller.phase == .findingSongs }
        #expect(harness.controller.stationNote == .finding)
        gate.signal()

        await poll { harness.controller.queue.current?.id == "tr_n1" }
        #expect(harness.controller.queue.currentEntry?.isHidden == false)
        await poll { harness.engine.loadRecords.count == 3 }
        #expect(harness.controller.phase != .findingSongs)
    }

    /// A refill refused while the connection changes keeps waiting, and the new connection plays the songs it asks for.
    @MainActor
    @Test func refillRefusedWhileConnectionChangesContinues() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        let firstBatch = (1...5).map { "tr_b\($0)" }
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.batches = [radioBatch(firstBatch.map { queueItemJSON($0) })]
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }

        _ = await harness.controller.startStation(.track("tr_1"))
        await poll { harness.controller.queue.entries.count == 10 }
        let last = try #require(harness.controller.queue.entries.last)
        stub.plan.update { plan in
            plan.batches = [problem(401, "unauthenticated"), problem(401, "unauthenticated")]
        }
        harness.controller.isConnectionChanging = true
        harness.controller.jump(to: last.id)
        await poll { harness.engine.loadRecords.count == 2 }
        harness.controller.next()
        await poll { harness.controller.phase == .findingSongs }
        await poll { stub.trackBodies.get().count >= 3 }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(harness.controller.phase == .findingSongs)
        #expect(harness.controller.stationProblem == nil)
        #expect(harness.controller.stationNote == .finding)

        stub.plan.update { plan in
            plan.batches = [radioBatch([queueItemJSON("tr_n1")])]
        }
        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "hs_new_key", clientName: "c")
        harness.controller.updateConnection(connection)
        harness.controller.isConnectionChanging = false
        await poll { harness.controller.queue.current?.id == "tr_n1" }
        await poll { harness.engine.loadRecords.count == 3 }
        #expect(harness.controller.phase != .findingSongs)
    }

    /// Pausing while waiting keeps the late song paused.
    @MainActor
    @Test func pausingWhileWaitingStaysPaused() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        let firstBatch = (1...5).map { "tr_b\($0)" }
        let gate = DispatchSemaphore(value: 0)
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.batches = [radioBatch(firstBatch.map { queueItemJSON($0) })]
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }
        defer { gate.signal() }

        _ = await harness.controller.startStation(.track("tr_1"))
        await poll { harness.controller.queue.entries.count == 10 }
        let last = try #require(harness.controller.queue.entries.last)
        stub.plan.update { plan in
            plan.batches = [radioBatch([queueItemJSON("tr_n1")])]
            plan.gate = gate
        }
        harness.controller.jump(to: last.id)
        await poll { stub.trackBodies.get().count == 2 }
        await poll { harness.engine.loadRecords.count == 2 }
        harness.controller.next()
        await poll { harness.controller.phase == .findingSongs }
        harness.controller.pause()
        #expect(harness.controller.isPlayRequested == false)
        #expect(harness.controller.phase == .findingSongs)
        gate.signal()

        await poll { harness.controller.queue.current?.id == "tr_n1" }
        await poll { harness.engine.loadRecords.count == 3 }
        let load = try #require(harness.engine.loadRecords.last)
        #expect(load.playing == false)
        #expect(harness.controller.isPlayRequested == false)
    }

    /// Play Next while waiting plays the added song at once, and the late
    /// station songs still join the queue after it.
    @MainActor
    @Test func playNextWhileWaitingPlaysThatSong() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        let firstBatch = (1...5).map { "tr_b\($0)" }
        let gate = DispatchSemaphore(value: 0)
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.batches = [radioBatch(firstBatch.map { queueItemJSON($0) })]
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }
        defer { gate.signal() }

        _ = await harness.controller.startStation(.track("tr_1"))
        await poll { harness.controller.queue.entries.count == 10 }
        let last = try #require(harness.controller.queue.entries.last)
        stub.plan.update { plan in
            plan.batches = [radioBatch([queueItemJSON("tr_n1")])]
            plan.gate = gate
        }
        harness.controller.jump(to: last.id)
        await poll { stub.trackBodies.get().count == 2 }
        await poll { harness.engine.loadRecords.count == 2 }
        harness.controller.next()
        await poll { harness.controller.phase == .findingSongs }

        harness.controller.playNext([plainSong("tr_x")])
        await poll { harness.controller.queue.current?.id == "tr_x" }
        await poll { harness.engine.loadRecords.count == 3 }
        #expect(harness.controller.phase != .findingSongs)
        gate.signal()
        await poll { harness.controller.queue.entries.count == 12 }
    }

    /// A 404 for more songs marks the station exhausted and ends the queue quietly.
    @MainActor
    @Test func station404EndsQuietly() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        let firstBatch = (1...5).map { "tr_b\($0)" }
        let gate = DispatchSemaphore(value: 0)
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.batches = [radioBatch(firstBatch.map { queueItemJSON($0) })]
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }
        defer { gate.signal() }

        _ = await harness.controller.startStation(.track("tr_1"))
        await poll { harness.controller.queue.entries.count == 10 }
        let last = try #require(harness.controller.queue.entries.last)
        stub.plan.update { plan in
            plan.batches = [problem(404, "not-found")]
            plan.gate = gate
        }
        harness.controller.jump(to: last.id)
        await poll { stub.trackBodies.get().count == 2 }
        await poll { harness.engine.loadRecords.count == 2 }
        harness.controller.next()
        await poll { harness.controller.phase == .findingSongs }
        gate.signal()

        await poll { harness.controller.phase == .idle }
        #expect(harness.controller.station?.isExhausted == true)
        #expect(harness.controller.stationProblem == nil)
        #expect(harness.controller.queue.current?.id == last.song.id)
    }

    /// A 503 while waiting shows the station failure, and Try Again continues the station.
    @MainActor
    @Test func station503ShowsFailureAndTryAgainPlaysOn() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        let firstBatch = (1...5).map { "tr_b\($0)" }
        let gate = DispatchSemaphore(value: 0)
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.batches = [radioBatch(firstBatch.map { queueItemJSON($0) })]
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }
        defer { gate.signal() }

        _ = await harness.controller.startStation(.track("tr_1"))
        await poll { harness.controller.queue.entries.count == 10 }
        let last = try #require(harness.controller.queue.entries.last)
        stub.plan.update { plan in
            plan.batches = [problem(503, "radio-unavailable")]
            plan.gate = gate
        }
        harness.controller.jump(to: last.id)
        await poll { stub.trackBodies.get().count == 2 }
        await poll { harness.engine.loadRecords.count == 2 }
        harness.controller.next()
        await poll { harness.controller.phase == .findingSongs }
        gate.signal()

        await poll {
            if case .failed(.station) = harness.controller.phase { return true }
            return false
        }
        #expect(harness.controller.stationProblem == .unavailable(after: nil))
        #expect(harness.controller.stationNote == .failed)

        stub.plan.update { plan in
            plan.batches = [radioBatch([queueItemJSON("tr_n1")])]
        }
        harness.controller.retry()
        await poll { harness.controller.queue.current?.id == "tr_n1" }
        await poll { harness.controller.stationProblem == nil }
        #expect(harness.controller.phase != .findingSongs)
    }

    /// A second start that fails while the first station waits for songs leaves
    /// the waiting station alone: the late refill still plays its song.
    @MainActor
    @Test func failingSecondStartLeavesWaitingStationAlone() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        let firstBatch = (1...5).map { "tr_b\($0)" }
        let gate = DispatchSemaphore(value: 0)
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.batches = [radioBatch(firstBatch.map { queueItemJSON($0) })]
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }
        defer { gate.signal() }

        _ = await harness.controller.startStation(.track("tr_1"))
        await poll { harness.controller.queue.entries.count == 10 }
        let last = try #require(harness.controller.queue.entries.last)
        stub.plan.update { plan in
            plan.batches = [radioBatch([queueItemJSON("tr_n1")])]
            plan.gate = gate
            plan.startReplies = [problem(422, "radio-empty")]
        }
        harness.controller.jump(to: last.id)
        await poll { stub.trackBodies.get().count == 2 }
        await poll { harness.engine.loadRecords.count == 2 }
        harness.controller.next()
        await poll { harness.controller.phase == .findingSongs }

        let error = await harness.controller.startStation(.track("tr_2"))
        #expect(error == .invalid(detail: nil))
        #expect(harness.controller.station?.id == "rs_1")
        #expect(harness.controller.phase == .findingSongs)
        gate.signal()

        await poll { harness.controller.queue.current?.id == "tr_n1" }
        #expect(harness.controller.phase != .findingSongs)
    }

    /// A play during a slow station start wins: the start returns nil at once
    /// and changes nothing.
    @MainActor
    @Test func playDuringSlowStartWins() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.startDelay = .milliseconds(500)
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }

        let start = Task { @MainActor in
            await harness.controller.startStation(.track("tr_1"))
        }
        await poll { stub.startBodies.get().count == 1 }
        harness.controller.play([plainSong("tr_9")], startingAt: 0)
        let error = await start.value
        #expect(error == nil)
        #expect(harness.controller.station == nil)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_9"])
    }

    /// Pausing during a slow station start cancels it: the start returns nil
    /// and nothing starts.
    @MainActor
    @Test func pausingDuringSlowStartStartsNothing() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.startDelay = .milliseconds(500)
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }

        harness.controller.play([plainSong("tr_9")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        let start = Task { @MainActor in
            await harness.controller.startStation(.track("tr_1"))
        }
        await poll { stub.startBodies.get().count == 1 }
        harness.controller.pause()
        let error = await start.value
        #expect(error == nil)
        #expect(harness.controller.station == nil)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_9"])
        #expect(harness.controller.isPlayRequested == false)
        #expect(harness.controller.phase == .paused)
    }

    /// Play Last inserts before the hidden station entries, and Clear removes
    /// only the visible upcoming songs, keeping the hidden ones.
    @MainActor
    @Test func playLastLandsBeforeHiddenAndClearKeepsThem() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        let firstBatch = (1...5).map { "tr_b\($0)" }
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.batches = [radioBatch(firstBatch.map { queueItemJSON($0) })]
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }

        _ = await harness.controller.startStation(.track("tr_1"))
        await poll { harness.controller.queue.entries.count == 10 }

        harness.controller.playLast([plainSong("tr_x")])
        #expect(harness.controller.queue.songs[1].id == "tr_x")
        #expect(harness.controller.queue.visibleCount == 2)
        #expect(harness.controller.queue.entries[1].isHidden == false)
        #expect(harness.controller.queue.entries[2].isHidden == true)

        harness.controller.clearUpcoming()
        #expect(harness.controller.queue.songs.map(\.id).contains("tr_x") == false)
        #expect(harness.controller.queue.entries.count == 10)
        #expect(harness.controller.queue.visibleCount == 1)
        #expect(harness.controller.queue.entries.dropFirst().allSatisfy { $0.isHidden })
    }

    /// Repeat goes off, one, off during a station, also on a song added inside it.
    @MainActor
    @Test func repeatSkipsAllDuringStationAndOnSongInsideIt() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }

        _ = await harness.controller.startStation(.track("tr_1"))
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        harness.controller.setRepeatMode(.all)
        #expect(harness.controller.repeatMode == .off)
        harness.controller.cycleRepeatMode()
        #expect(harness.controller.repeatMode == .one)
        harness.controller.cycleRepeatMode()
        #expect(harness.controller.repeatMode == .off)

        harness.controller.playNext([plainSong("tr_x")])
        let added = try #require(harness.controller.queue.entries.first { $0.song.id == "tr_x" })
        harness.controller.jump(to: added.id)
        #expect(harness.controller.queue.currentEntry?.isStation == false)
        #expect(harness.controller.allowsRepeatAll == false)
        harness.controller.setRepeatMode(.all)
        #expect(harness.controller.repeatMode == .off)
        harness.controller.cycleRepeatMode()
        #expect(harness.controller.repeatMode == .one)
    }

    /// A relaunch restores the station and which entries were hidden, without
    /// sending a radio request, and connecting sends none either.
    @MainActor
    @Test func relaunchRestoresStationAndHiddenEntries() async throws {
        let stub = StationStub()
        let startIDs = (1...5).map { "tr_s\($0)" }
        let firstBatch = (1...5).map { "tr_b\($0)" }
        stub.plan.update { plan in
            plan.startReply = radioStart(items: startIDs.map { queueItemJSON($0) })
            plan.batches = [radioBatch(firstBatch.map { queueItemJSON($0) })]
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }

        _ = await harness.controller.startStation(.track("tr_1"))
        await poll { harness.controller.queue.entries.count == 10 }
        // The queue is stored once with the first five songs and again with the refill; the second one counts.
        await poll { harness.library.setting(StoredQueue.self, key: QueueKeeper.queueKey)?.songs.count == 10 }
        let requestsBefore = stub.startBodies.get().count + stub.trackBodies.get().count

        let (second, engine) = restoredController(harness)
        #expect(second.station?.title == "Test Radio")
        #expect(second.queue.entries.count == 10)
        #expect(second.queue.visibleCount == 1)
        #expect(second.queue.entries.dropFirst().allSatisfy { $0.isHidden })
        #expect(second.phase == .idle)

        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
        second.updateConnection(connection)
        second.resumeStation()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(stub.startBodies.get().count + stub.trackBodies.get().count == requestsBefore)
        #expect(engine.loadRecords.isEmpty)

        // The first play continues without a request: nine station entries still follow.
        second.play()
        await poll { engine.loadRecords.count == 1 }
        #expect(stub.startBodies.get().count + stub.trackBodies.get().count == requestsBefore)
    }

    /// An old stored queue without a station still loads, without a station.
    @MainActor
    @Test func oldStoredQueueJSONStillLoads() async throws {
        let legacy = """
        {"songs":[{"id":"tr_1","title":"One","artists":[],"duration":120,"availability":"local",
        "inLibrary":true,"isExplicit":false,"hasImage":false,
        "feedback":{"isLiked":false,"isDisliked":false,"rating":0}}],"currentIndex":0}
        """
        let data = Data(legacy.replacingOccurrences(of: "\n", with: "").utf8)
        let stored = try JSONDecoder().decode(StoredQueue.self, from: data)
        #expect(stored.station == nil)
        #expect(stored.stationIndices == nil)
        #expect(stored.revealedIndices == nil)
        #expect(stored.songs.map(\.id) == ["tr_1"])
    }

    /// Without acquisition permission, remote station songs are left out.
    @MainActor
    @Test func withoutAcquisitionRemoteSongsAreLeftOut() async throws {
        let stub = StationStub()
        stub.plan.update { plan in
            plan.startReply = radioStart(items: [
                queueItemJSON("tr_remote", availability: "remote"),
                queueItemJSON("tr_local", availability: "local"),
            ])
        }
        let harness = try PlaybackHarness(handler: stub.handler)
        defer { harness.shutdown() }
        harness.controller.canAcquire = false

        let error = await harness.controller.startStation(.track("tr_1"))
        #expect(error == nil)
        #expect(harness.controller.queue.songs.map(\.id) == ["tr_local"])
    }
}

// SPDX-License-Identifier: MPL-2.0
// PlayReporterTests: counting thresholds, start report order, pending plays and queue declarations.
import Foundation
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

/// A JSON response.
private func json(_ text: String, status: Int) -> StubResponse {
    StubResponse.data(
        Data(text.utf8),
        status: status,
        headers: ["Content-Type": "application/json"]
    )
}

/// Every value of a repeated form field.
private func formAll(_ request: StubRequest, _ name: String) -> [String] {
    request.formValues.filter { $0.name == name }.map(\.value)
}

/// The reporting requests a stub server received, in order.
private func reportingRequests(_ server: StubServer) -> [StubRequest] {
    server.requests.filter {
        $0.path.hasSuffix("/rest/scrobble") || $0.path.hasSuffix("/rest/reportPlayback")
    }
}

/// Scrobble requests with the given submission flag.
private func scrobbles(_ server: StubServer, submission: Bool) -> [StubRequest] {
    server.requests.filter {
        $0.path.hasSuffix("/rest/scrobble") && form($0, "submission") == (submission ? "true" : "false")
    }
}

/// A song for tests.
private func song(_ id: String, duration: TimeInterval = 120) -> Song {
    Song(id: id, title: "Song \(id)", artists: [], duration: duration, availability: .local)
}

/// A handler answering stored-file lookups, streams and recording endpoints.
private func playbackHandler(
    scrobbleAnswer: @escaping @Sendable (StubRequest) -> StubResponse = { _ in envelope("") }
) -> @Sendable (StubRequest) -> StubResponse {
    { request in
        if request.path.hasSuffix("/rest/getSong") {
            return songResponse(id: requestID(request) ?? "tr_1", contentType: "audio/flac", suffix: "flac")
        }
        if request.path.hasSuffix("/rest/stream") {
            return audioResponse()
        }
        if request.path.hasSuffix("/rest/scrobble") {
            return scrobbleAnswer(request)
        }
        return envelope("")
    }
}

@Suite("PlayReporter")
struct PlayReporterTests {
    /// Checks the threshold: half the song, the 240 second floor and unknown lengths.
    @Test func thresholdRules() {
        #expect(!PlayReporter.thresholdReached(position: 59, duration: 120))
        #expect(PlayReporter.thresholdReached(position: 60, duration: 120))
        #expect(!PlayReporter.thresholdReached(position: 239, duration: 600))
        #expect(PlayReporter.thresholdReached(position: 240, duration: 600))
        #expect(!PlayReporter.thresholdReached(position: 239, duration: nil))
        #expect(PlayReporter.thresholdReached(position: 240, duration: nil))
        #expect(!PlayReporter.thresholdReached(position: 120, duration: 0))
        #expect(!PlayReporter.thresholdReached(position: 239, duration: 0))
        #expect(PlayReporter.thresholdReached(position: 240, duration: 0))
    }

    /// Checks the start reports arrive in order, a song counts once, and a song
    /// played again counts again.
    @MainActor
    @Test func startOrderAndCountOncePerPlay() async throws {
        let harness = try PlaybackHarness(handler: playbackHandler())
        defer { harness.shutdown() }

        let first = song("tr_1", duration: 120)
        let second = song("tr_2", duration: 100)
        harness.controller.play([first, second], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token1 = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token1)
        await poll { harness.controller.phase == .playing }

        // The start reports for the first song arrive in order.
        await poll { reportingRequests(harness.server).count >= 3 }
        let start = reportingRequests(harness.server).prefix(3).map { request -> String in
            if request.path.hasSuffix("/rest/scrobble") {
                return "scrobble \(form(request, "submission") ?? "?") \(form(request, "id") ?? "?")"
            }
            return "report \(form(request, "state") ?? "?") \(form(request, "ignoreScrobble") ?? "?") \(form(request, "mediaId") ?? "?")"
        }
        #expect(Array(start) == [
            "scrobble false tr_1",
            "report starting true tr_1",
            "report playing false tr_1",
        ])

        // Below half the song nothing counts; at half it counts once.
        harness.engine.emit(.position(30, received: nil), token: token1)
        harness.engine.emit(.position(60, received: nil), token: token1)
        await poll { scrobbles(harness.server, submission: true).count == 1 }
        let counted = try #require(scrobbles(harness.server, submission: true).first)
        #expect(form(counted, "id") == "tr_1")
        #expect(form(counted, "time") != nil)
        harness.engine.emit(.position(90, received: nil), token: token1)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(scrobbles(harness.server, submission: true).count == 1)
        await poll { harness.library.pendingPlays().isEmpty }

        // The song ends and the next one starts; the ended song reports stopped.
        harness.engine.emit(.ended, token: token1)
        await poll { harness.engine.loadRecords.count == 2 }
        let token2 = try #require(harness.engine.loadRecords.last).item.token
        await poll {
            reportingRequests(harness.server).contains {
                $0.path.hasSuffix("/rest/reportPlayback")
                    && form($0, "state") == "stopped"
                    && form($0, "ignoreScrobble") == "true"
                    && form($0, "mediaId") == "tr_1"
            }
        }
        #expect(reportingRequests(harness.server).contains {
            $0.path.hasSuffix("/rest/reportPlayback")
                && form($0, "state") == "stopped"
                && form($0, "ignoreScrobble") == "true"
                && form($0, "mediaId") == "tr_1"
        })

        harness.engine.emit(.playing, token: token2)
        harness.engine.emit(.position(49, received: nil), token: token2)
        harness.engine.emit(.position(50, received: nil), token: token2)
        await poll { scrobbles(harness.server, submission: true).count == 2 }
        #expect(form(try #require(scrobbles(harness.server, submission: true).last), "id") == "tr_2")

        // Playing the first song again counts a second play for it.
        harness.controller.play([first], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 3 }
        let token3 = try #require(harness.engine.loadRecords.last).item.token
        harness.engine.emit(.playing, token: token3)
        harness.engine.emit(.position(60, received: nil), token: token3)
        await poll { scrobbles(harness.server, submission: true).count == 3 }
        let ids = scrobbles(harness.server, submission: true).compactMap { form($0, "id") }
        #expect(ids == ["tr_1", "tr_2", "tr_1"])
        await poll { harness.library.pendingPlays().isEmpty }
    }

    /// Checks a play counted while the server is unavailable is kept without an
    /// attempt and sent when the server answers again.
    @MainActor
    @Test func offlinePlayKeptAndSentLater() async throws {
        let available = Locked(false)
        let harness = try PlaybackHarness(handler: playbackHandler { _ in
            available.get()
                ? envelope("")
                : json(#"{"type":"https://hearthsound.app/problems/unavailable","title":"Unavailable","status":503,"code":"unavailable"}"#, status: 503)
        })
        defer { harness.shutdown() }

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        harness.engine.emit(.position(60, received: nil), token: token)
        await poll { scrobbles(harness.server, submission: true).count == 1 }
        await poll { !harness.library.pendingPlays().isEmpty }
        let pending = try #require(harness.library.pendingPlays().first)
        #expect(pending.songID == "tr_1")
        #expect(pending.attempts == 0)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(harness.library.pendingPlays().count == 1)

        // The network came back: a drain sends the stored play once.
        available.set(true)
        harness.controller.drainPendingPlays()
        await poll { harness.library.pendingPlays().isEmpty }
        #expect(scrobbles(harness.server, submission: true).count == 2)
    }

    /// Checks three refusals drop a pending play.
    @MainActor
    @Test func threeRefusalsDropPendingPlay() async throws {
        let harness = try PlaybackHarness(handler: playbackHandler { _ in
            json("{}", status: 400)
        })
        defer { harness.shutdown() }

        harness.controller.play([song("tr_1")], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        harness.engine.emit(.position(60, received: nil), token: token)

        // First refusal counts one attempt and keeps the play.
        await poll { harness.library.pendingPlays().first?.attempts == 1 }
        harness.controller.drainPendingPlays()
        await poll { harness.library.pendingPlays().first?.attempts == 2 }
        harness.controller.drainPendingPlays()
        await poll { harness.library.pendingPlays().isEmpty }
        #expect(scrobbles(harness.server, submission: true).count == 3)
    }

    /// Checks the queue declaration is debounced, capped at fifty following
    /// songs and skipped when nothing follows.
    @MainActor
    @Test func queueDeclarationRules() async throws {
        let harness = try PlaybackHarness(handler: playbackHandler())
        defer { harness.shutdown() }

        let songs = (0..<60).map { song("tr_\($0)", duration: 100) }
        func queueRequests() -> [StubRequest] {
            harness.server.requests.filter { $0.path.hasSuffix("/rest/hsSetQueue") }
        }

        harness.controller.play(songs, startingAt: 0)
        try? await Task.sleep(for: .milliseconds(20))
        await waitForDeadline(harness.clock, after: 0.5)
        // Two quick moves replace the pending declaration.
        harness.controller.next()
        harness.controller.next()
        try? await Task.sleep(for: .milliseconds(20))
        await waitForDeadline(harness.clock, after: 0.5)
        #expect(queueRequests().isEmpty)
        harness.clock.advance(by: .seconds(0.5))
        await poll { queueRequests().count == 1 }
        let request = try #require(queueRequests().first)
        #expect(form(request, "current") == "tr_2")
        #expect(form(request, "client") == "c")
        let next = formAll(request, "next")
        #expect(next.count == 50)
        #expect(next.first == "tr_3")
        #expect(next.last == "tr_52")

        // Moving to the last song has nothing following it: no declaration is sent.
        harness.controller.play(songs, startingAt: 58)
        try? await Task.sleep(for: .milliseconds(20))
        await waitForDeadline(harness.clock, after: 0.5)
        harness.controller.next()
        try? await Task.sleep(for: .milliseconds(20))
        harness.clock.advance(by: .seconds(0.5))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(queueRequests().count == 1)
    }

    /// Checks an early-ended growing stream counts one play across its reload.
    @MainActor
    @Test func earlyEndedGrowingStreamCountsOnce() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/getSong") {
                return songResponse(id: "tr_1", contentType: "", suffix: "", duration: 180)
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

        let remote = Song(
            id: "tr_1",
            title: "Growing",
            artists: [],
            duration: 180,
            availability: .acquiring
        )
        harness.controller.play([remote], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }

        // Past the halfway point the play counts once.
        harness.engine.emit(.position(100, received: 120), token: token)
        await poll { scrobbles(harness.server, submission: true).count == 1 }
        await poll { harness.library.pendingPlays().isEmpty }

        // The growing stream ends early and reloads from the start.
        harness.engine.emit(.ended, token: token)
        await poll { harness.controller.phase == .recovering }
        await waitForDeadline(harness.clock, after: 0.5)
        harness.clock.advance(by: .seconds(0.51))
        await poll { harness.engine.loadRecords.count == 2 }
        harness.engine.emit(.playing, token: token)
        await poll { harness.controller.phase == .playing }
        harness.engine.emit(.position(100, received: 120), token: token)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(scrobbles(harness.server, submission: true).count == 1)
    }

    /// Finishing while a drain is in flight lets the play on its way end and sends each play once.
    @MainActor
    @Test func finishDuringDrainSendsEachPlayOnce() async throws {
        let harness = try PlaybackHarness { request in
            if request.path.hasSuffix("/rest/scrobble") {
                return StubResponse.chunks(
                    [.init(Data("{\"subsonic-response\":{\"status\":\"ok\"}}".utf8), delay: .milliseconds(200))],
                    headers: ["Content-Type": "application/json"]
                )
            }
            return envelope("")
        }
        defer { harness.shutdown() }
        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
        let startedAt = Date(timeIntervalSinceNow: -30)
        await harness.library.addPlay(PendingPlay(id: "p1", songID: "tr_1", startedAt: startedAt, attempts: 0))
        await harness.library.addPlay(PendingPlay(id: "p2", songID: "tr_2", startedAt: startedAt, attempts: 0))
        let reporter = PlayReporter(
            rest: RestClient(connection: connection, http: harness.client),
            store: harness.library,
            clock: harness.clock
        )
        reporter.drain()
        await poll { scrobbles(harness.server, submission: true).count == 1 }
        await reporter.finish()

        // The play on its way finished; the second one waits for the next session.
        #expect(scrobbles(harness.server, submission: true).compactMap { form($0, "id") } == ["tr_1"])
        #expect(harness.library.pendingPlays().map(\.songID) == ["tr_2"])

        // The next session sends the remaining play, and nothing is sent twice.
        let next = PlayReporter(
            rest: RestClient(connection: connection, http: harness.client),
            store: harness.library,
            clock: harness.clock
        )
        next.drain()
        await poll { harness.library.pendingPlays().isEmpty }
        #expect(scrobbles(harness.server, submission: true).compactMap { form($0, "id") } == ["tr_1", "tr_2"])
    }
}

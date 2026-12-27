// SPDX-License-Identifier: MPL-2.0
// SearchModelTests: the 300 ms debounce, stale answers and trimming.
import Foundation
import HSNativeAPI
import HSPlayback
import HSRestAPI
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import Testing

@Suite("SearchModel")
struct SearchModelTests {
    /// Checks the debounce, a trimmed query and that a stale answer is dropped.
    @MainActor
    @Test func debounceDropsStaleAnswers() async throws {
        let gate = DispatchSemaphore(value: 0)
        let harness = try ScreensHarness { request in
            guard request.path == "/api/v1/search" else {
                return json("{}", status: 404)
            }
            let query = request.queryValue("q") ?? ""
            if query == "first" {
                gate.wait()
            }
            let id = query == "first" ? "tr_old" : "tr_new"
            let title = query == "first" ? "Old" : "New"
            return json("""
            {
              "tracks": [
                {"id":"\(id)","title":"\(title)","artists":[],"availability":"local","inLibrary":true,
                 "liked":false,"disliked":false,"hasImage":false,"score":1.0}
              ],
              "albums": [],
              "artists": [],
              "incomplete": false
            }
            """)
        }
        defer {
            gate.signal()
            harness.shutdown()
        }

        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
        let native = NativeAPI(connection: connection, http: harness.client)
        let rest = RestClient(connection: connection, http: harness.client)
        let account = sampleAccount(address: harness.server.baseURL)
        let playback = PlaybackController(
            engine: harness.engine,
            session: harness.session,
            media: harness.media,
            rest: rest,
            canAcquire: account.canAcquire,
            mediaDirectory: MediaDirectory(accountID: "search", cachesDirectory: harness.cachesDirectory),
            library: LibraryStore(
                accountID: "search",
                supportDirectory: harness.supportDirectory,
                log: HSLog { _, _ in }
            ),
            http: harness.client,
            clock: harness.clock
        )
        let search = SearchModel(
            native: native,
            playback: playback,
            canAcquire: true,
            clock: harness.clock,
            log: HSLog { _, _ in }
        )

        search.query = "   "
        #expect(search.state == .idle)
        #expect(harness.server.requests.isEmpty)

        search.query = "first"
        #expect(search.state == .loading)
        #expect(harness.server.requests.isEmpty)
        await waitForDeadline(harness.clock, after: 0.3)
        harness.clock.advance(by: .seconds(0.29))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(harness.server.requests.isEmpty)
        harness.clock.advance(by: .seconds(0.02))
        await poll { harness.server.requests.count == 1 }
        let firstRequest = try #require(harness.server.requests.first)
        #expect(firstRequest.queryValue("q") == "first")
        #expect(firstRequest.queryValue("kinds") == "tracks")
        #expect(firstRequest.queryValue("limit") == "30")
        #expect(firstRequest.header("authorization") == "Bearer k")

        // A newer query while the first answer is still blocked.
        search.query = "second"
        #expect(search.state == .loading)
        await waitForDeadline(harness.clock, after: 0.3)
        harness.clock.advance(by: .seconds(0.31))
        await poll { harness.server.requests.count == 2 }
        await poll {
            if case .results(let songs) = search.state {
                return songs.map(\.id) == ["tr_new"]
            }
            return false
        }
        if case .results(let songs) = search.state {
            #expect(songs.map(\.id) == ["tr_new"])
        } else {
            Issue.record("expected the new results, got \(search.state)")
        }

        // The stale first answer arrives late and is dropped.
        gate.signal()
        try? await Task.sleep(for: .milliseconds(80))
        if case .results(let songs) = search.state {
            #expect(songs.map(\.id) == ["tr_new"])
        } else {
            Issue.record("stale answer replaced the state: \(search.state)")
        }

        search.query = "   "
        #expect(search.state == .idle)
    }

    /// Checks an empty result list becomes `.empty`.
    @MainActor
    @Test func emptyResults() async throws {
        let harness = try ScreensHarness { request in
            guard request.path == "/api/v1/search" else {
                return json("{}", status: 404)
            }
            return json(#"{"tracks":[],"albums":[],"artists":[],"incomplete":false}"#)
        }
        defer { harness.shutdown() }
        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
        let native = NativeAPI(connection: connection, http: harness.client)
        let rest = RestClient(connection: connection, http: harness.client)
        let account = sampleAccount(address: harness.server.baseURL)
        let playback = PlaybackController(
            engine: harness.engine,
            session: harness.session,
            media: harness.media,
            rest: rest,
            canAcquire: account.canAcquire,
            mediaDirectory: MediaDirectory(accountID: "search", cachesDirectory: harness.cachesDirectory),
            library: LibraryStore(
                accountID: "search",
                supportDirectory: harness.supportDirectory,
                log: HSLog { _, _ in }
            ),
            http: harness.client,
            clock: harness.clock
        )
        let search = SearchModel(
            native: native,
            playback: playback,
            canAcquire: true,
            clock: harness.clock,
            log: HSLog { _, _ in }
        )
        search.query = "nothing"
        await waitForDeadline(harness.clock, after: 0.3)
        harness.clock.advance(by: .seconds(0.31))
        await poll { search.state == .empty }
        #expect(search.state == .empty)
    }

    /// Checks a resync after lost events refreshes rows to their stored state.
    @MainActor
    @Test func resyncRefreshesRows() async throws {
        let stored = Locked(false)
        let harness = try ScreensHarness { request in
            guard request.path == "/api/v1/search" else {
                return json("{}", status: 404)
            }
            let availability = stored.get() ? "local" : "remote"
            return json("""
            {
              "tracks": [
                {"id":"tr_1","title":"Song","artists":[],"availability":"\(availability)","inLibrary":\(stored.get() ? "true" : "false"),
                 "liked":false,"disliked":false,"hasImage":false,"score":1.0}
              ],
              "albums": [],
              "artists": [],
              "incomplete": false
            }
            """)
        }
        defer { harness.shutdown() }
        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
        let native = NativeAPI(connection: connection, http: harness.client)
        let rest = RestClient(connection: connection, http: harness.client)
        let account = sampleAccount(address: harness.server.baseURL)
        let playback = PlaybackController(
            engine: harness.engine,
            session: harness.session,
            media: harness.media,
            rest: rest,
            canAcquire: account.canAcquire,
            mediaDirectory: MediaDirectory(accountID: "search", cachesDirectory: harness.cachesDirectory),
            library: LibraryStore(
                accountID: "search",
                supportDirectory: harness.supportDirectory,
                log: HSLog { _, _ in }
            ),
            http: harness.client,
            clock: harness.clock
        )
        let search = SearchModel(
            native: native,
            playback: playback,
            canAcquire: true,
            clock: harness.clock,
            log: HSLog { _, _ in }
        )
        search.query = "song"
        await waitForDeadline(harness.clock, after: 0.3)
        harness.clock.advance(by: .seconds(0.31))
        await poll {
            if case .results(let songs) = search.state {
                return songs.first?.availability == .remote
            }
            return false
        }
        stored.set(true)
        search.resync()
        await poll {
            if case .results(let songs) = search.state {
                return songs.first?.availability == .local
            }
            return false
        }
        if case .results(let songs) = search.state {
            #expect(songs.first?.availability == .local)
        } else {
            Issue.record("expected stored result, got \(search.state)")
        }
        let searchRequests = harness.server.requests.filter { $0.path == "/api/v1/search" }
        #expect(searchRequests.count == 2)
    }
}

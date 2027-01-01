// SPDX-License-Identifier: MPL-2.0
// SearchModelTests: the 300 ms debounce, stale answers, trimming, the Top
// Result order and the paged search list.
import Foundation
import HSEvents
import HSModel
import HSNativeAPI
import HSPlayback
import HSRestAPI
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// A song with only an id and title.
private func song(_ id: String, title: String = "Song") -> Song {
    Song(id: id, title: title, availability: .local, inLibrary: true)
}

/// An album with only an id and title.
private func album(_ id: String, title: String = "Album") -> Album {
    Album(id: id, title: title)
}

/// An artist with only an id and name.
private func artist(_ id: String, name: String = "Artist") -> Artist {
    Artist(id: id, name: name)
}

/// Builds a search model over a harness.
@MainActor
private func makeSearch(_ harness: ScreensHarness) -> SearchModel {
    let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
    let native = NativeAPI(connection: connection, http: harness.client)
    let rest = RestClient(connection: connection, http: harness.client)
    let account = sampleAccount(address: harness.server.baseURL)
    let library = LibraryStore(
        accountID: "search",
        supportDirectory: harness.supportDirectory,
        log: HSLog { _, _ in }
    )
    let playback = PlaybackController(
        engine: harness.engine,
        session: harness.session,
        media: harness.media,
        rest: rest,
        native: native,
        canAcquire: account.canAcquire,
        mediaDirectory: MediaDirectory(accountID: "search", cachesDirectory: harness.cachesDirectory),
        library: library,
        songFiles: SongFiles(accountID: "search", cachesDirectory: harness.cachesDirectory, supportDirectory: harness.supportDirectory, library: library),
        http: harness.client,
        clock: harness.clock
    )
    return SearchModel(
        native: native,
        playback: playback,
        canAcquire: true,
        clock: harness.clock,
        log: HSLog { _, _ in }
    )
}

@Suite("SearchModel")
struct SearchModelTests {
    /// Checks the debounce, a trimmed query, all three kinds and that a stale
    /// answer is dropped.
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

        let search = makeSearch(harness)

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
        #expect(firstRequest.queryValue("kinds") == "artists,albums,tracks")
        #expect(firstRequest.queryValue("limit") == "30")
        #expect(firstRequest.header("authorization") == "Bearer k")

        // A newer query while the first answer is still blocked.
        search.query = "second"
        #expect(search.state == .loading)
        await waitForDeadline(harness.clock, after: 0.3)
        harness.clock.advance(by: .seconds(0.31))
        await poll { harness.server.requests.count == 2 }
        await poll {
            if case .results(let results) = search.state {
                return results.songs.map(\.id) == ["tr_new"]
            }
            return false
        }
        if case .results(let results) = search.state {
            #expect(results.songs.map(\.id) == ["tr_new"])
        } else {
            Issue.record("expected the new results, got \(search.state)")
        }

        // The stale first answer arrives late and is dropped.
        gate.signal()
        try? await Task.sleep(for: .milliseconds(80))
        if case .results(let results) = search.state {
            #expect(results.songs.map(\.id) == ["tr_new"])
        } else {
            Issue.record("stale answer replaced the state: \(search.state)")
        }

        search.query = "   "
        #expect(search.state == .idle)
    }

    /// Checks an empty result list becomes `.empty`, and that albums and
    /// artists alone are results.
    @MainActor
    @Test func emptyAndSingleKindResults() async throws {
        let harness = try ScreensHarness { request in
            guard request.path == "/api/v1/search" else {
                return json("{}", status: 404)
            }
            let query = request.queryValue("q") ?? ""
            if query == "nothing" {
                return json(#"{"tracks":[],"albums":[],"artists":[],"incomplete":false}"#)
            }
            return json("""
            {
              "tracks": [],
              "albums": [{"id":"al_1","title":"Amber","hasImage":false,"inLibrary":true,"score":1.0}],
              "artists": [],
              "incomplete": false
            }
            """)
        }
        defer { harness.shutdown() }
        let search = makeSearch(harness)

        search.query = "nothing"
        await waitForDeadline(harness.clock, after: 0.3)
        harness.clock.advance(by: .seconds(0.31))
        await poll { search.state == .empty }
        #expect(search.state == .empty)

        search.query = "amber"
        await waitForDeadline(harness.clock, after: 0.3)
        harness.clock.advance(by: .seconds(0.31))
        await poll {
            if case .results(let results) = search.state {
                return results.albums.count == 1 && results.top != nil
            }
            return false
        }
        if case .results(let results) = search.state {
            #expect(results.albums.map(\.id) == ["al_1"])
            #expect(results.top == .album(album("al_1", title: "Amber")))
        }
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
        let search = makeSearch(harness)
        search.query = "song"
        await waitForDeadline(harness.clock, after: 0.3)
        harness.clock.advance(by: .seconds(0.31))
        await poll {
            if case .results(let results) = search.state {
                return results.songs.first?.availability == .remote
            }
            return false
        }
        stored.set(true)
        search.resync()
        await poll {
            if case .results(let results) = search.state {
                return results.songs.first?.availability == .local
            }
            return false
        }
        if case .results(let results) = search.state {
            #expect(results.songs.first?.availability == .local)
        } else {
            Issue.record("expected stored result, got \(search.state)")
        }
        let searchRequests = harness.server.requests.filter { $0.path == "/api/v1/search" }
        #expect(searchRequests.count == 2)
    }

    /// The lowest id wins nothing: the highest score is the Top Result, a tie
    /// goes to the artist, then the album, then the song, and otherwise the
    /// server order keeps the earlier hit.
    @Test func topResultOrder() {
        let scores: [String: Double] = [
            "ar_1": 0.5,
            "al_1": 0.5,
            "tr_1": 0.5,
            "tr_2": 0.5,
            "al_2": 0.8,
        ]
        let tied = SearchModel.topResult(
            artists: [artist("ar_1")],
            albums: [album("al_1"), album("al_2")],
            songs: [song("tr_1"), song("tr_2")],
            scores: scores
        )
        #expect(tied == .album(album("al_2")))

        let artistWins = SearchModel.topResult(
            artists: [artist("ar_1")],
            albums: [album("al_1")],
            songs: [song("tr_1")],
            scores: ["ar_1": 1, "al_1": 1, "tr_1": 1]
        )
        #expect(artistWins == .artist(artist("ar_1")))

        let albumBeforeSong = SearchModel.topResult(
            artists: [],
            albums: [album("al_1")],
            songs: [song("tr_1")],
            scores: ["al_1": 1, "tr_1": 1]
        )
        #expect(albumBeforeSong == .album(album("al_1")))

        let firstSongKept = SearchModel.topResult(
            artists: [],
            albums: [],
            songs: [song("tr_1"), song("tr_2")],
            scores: ["tr_1": 1, "tr_2": 1]
        )
        #expect(firstSongKept == .song(song("tr_1")))

        #expect(SearchModel.topResult(artists: [], albums: [], songs: [], scores: [:]) == nil)
    }
}

@Suite("SearchListModel")
struct SearchListModelTests {
    /// Pages append unseen ids, ask for the next cursor and stop once complete.
    @MainActor
    @Test func pagingSkipsRepeatedIDs() async {
        let cursors = Locked<[String?]>([])
        let model = SearchListModel(kind: .albums, query: "amber") { cursor in
            cursors.update { $0.append(cursor) }
            if cursor == nil {
                return SearchPage(
                    songs: [],
                    albums: [album("al_1"), album("al_2")],
                    artists: [],
                    scores: [:],
                    nextCursor: "cur-2",
                    incomplete: false
                )
            }
            return SearchPage(
                songs: [],
                albums: [album("al_2"), album("al_3")],
                artists: [],
                scores: [:],
                nextCursor: nil,
                incomplete: true
            )
        }
        await model.loadNextIfNeeded()
        #expect(model.albums.map(\.id) == ["al_1", "al_2"])
        #expect(!model.isComplete)
        #expect(!model.failed)
        await model.loadNextIfNeeded()
        #expect(model.albums.map(\.id) == ["al_1", "al_2", "al_3"])
        #expect(model.isComplete)
        #expect(model.incompleteSources)
        #expect(cursors.get() == [nil, "cur-2"])
        await model.loadNextIfNeeded()
        #expect(cursors.get().count == 2)
    }

    /// A failed page keeps the loaded items, stops automatic loads and Try
    /// Again asks for the same page.
    @MainActor
    @Test func failureKeepsLoadedAndRetryAsksSamePage() async {
        let asked = Locked<[String?]>([])
        let attempts = Locked(0)
        let model = SearchListModel(kind: .tracks, query: "song") { cursor in
            asked.update { $0.append(cursor) }
            let attempt = attempts.update { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                return SearchPage(
                    songs: [song("tr_1")],
                    albums: [],
                    artists: [],
                    scores: [:],
                    nextCursor: "cur-2",
                    incomplete: false
                )
            }
            if attempt == 2 {
                throw HSError.offline
            }
            return SearchPage(
                songs: [song("tr_2")],
                albums: [],
                artists: [],
                scores: [:],
                nextCursor: nil,
                incomplete: false
            )
        }
        await model.loadNextIfNeeded()
        #expect(model.songs.map(\.id) == ["tr_1"])
        await model.loadNextIfNeeded()
        #expect(model.failed)
        #expect(model.songs.map(\.id) == ["tr_1"])
        await model.loadNextIfNeeded()
        #expect(attempts.get() == 2)
        await model.retry()
        #expect(!model.failed)
        #expect(model.songs.map(\.id) == ["tr_1", "tr_2"])
        #expect(model.isComplete)
        #expect(asked.get() == [nil, "cur-2", "cur-2"])
    }

    /// Optimistic changes update loaded rows of every kind.
    @MainActor
    @Test func changeUpdatesLoadedRows() async {
        let songs = SearchListModel(kind: .tracks, query: "song") { _ in
            SearchPage(
                songs: [song("tr_1")],
                albums: [],
                artists: [],
                scores: [:],
                nextCursor: nil,
                incomplete: false
            )
        }
        await songs.loadNextIfNeeded()
        songs.apply(EntityChange(
            id: "tr_1",
            feedback: Feedback(isLiked: true, rating: 4),
            inLibrary: false
        ))
        #expect(songs.songs[0].feedback == Feedback(isLiked: true, rating: 4))
        #expect(!songs.songs[0].inLibrary)

        let albums = SearchListModel(kind: .albums, query: "album") { _ in
            SearchPage(
                songs: [],
                albums: [album("al_1")],
                artists: [],
                scores: [:],
                nextCursor: nil,
                incomplete: false
            )
        }
        await albums.loadNextIfNeeded()
        albums.apply(EntityChange(id: "al_1", inLibrary: true))
        #expect(albums.albums[0].inLibrary)
    }

    /// Availability events update loaded song rows.
    @MainActor
    @Test func availabilityEventUpdatesLoadedSong() async {
        let model = SearchListModel(kind: .tracks, query: "song") { _ in
            SearchPage(
                songs: [Song(id: "tr_1", title: "Song", availability: .acquiring, inLibrary: true)],
                albums: [],
                artists: [],
                scores: [:],
                nextCursor: nil,
                incomplete: false
            )
        }
        await model.loadNextIfNeeded()
        model.apply(ServerEvent.trackAvailability(songID: "tr_1", availability: .local))
        #expect(model.songs[0].availability == .local)
    }

    /// A cancelled page request leaves the list as it was instead of showing
    /// a failure.
    @MainActor
    @Test func cancelledRequestIsNotAFailure() async {
        let attempts = Locked(0)
        let model = SearchListModel(kind: .tracks, query: "song") { _ in
            let attempt = attempts.update { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                throw HSError.cancelled
            }
            return SearchPage(
                songs: [song("tr_1")],
                albums: [],
                artists: [],
                scores: [:],
                nextCursor: nil,
                incomplete: false
            )
        }
        await model.loadNextIfNeeded()
        #expect(!model.failed)
        #expect(model.songs.isEmpty)
        await model.loadNextIfNeeded()
        #expect(model.songs.map(\.id) == ["tr_1"])
    }

    /// A page load finishes even when the row that started it scrolls away
    /// and cancels its task.
    @MainActor
    @Test func scrollingAwayDoesNotCancelThePage() async {
        let model = SearchListModel(kind: .tracks, query: "song") { _ in
            try await Task.sleep(for: .milliseconds(150))
            return SearchPage(
                songs: [song("tr_1")],
                albums: [],
                artists: [],
                scores: [:],
                nextCursor: nil,
                incomplete: false
            )
        }
        let caller = Task { await model.loadNextIfNeeded() }
        await poll { model.isLoading }
        caller.cancel()
        await caller.value
        #expect(model.songs.map(\.id) == ["tr_1"])
        #expect(!model.failed)
    }
}

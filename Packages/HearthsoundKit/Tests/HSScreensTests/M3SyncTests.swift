// SPDX-License-Identifier: MPL-2.0
// M3SyncTests: the Recently Added window, Home list paging, single random and
// starred draws, and random songs.
import Foundation
import HSModel
import HSNativeAPI
import HSRestAPI
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// A quiet log for tests.
private func quietLog() -> HSLog {
    HSLog { _, _ in }
}

/// The form fields of one request, keyed by name.
private func form(_ request: StubRequest) -> [String: String] {
    Dictionary(request.formValues.map { ($0.name, $0.value) }, uniquingKeysWith: { _, new in new })
}

/// An RFC 3339 timestamp string.
private func stamp(_ date: Date) -> String {
    Date.ISO8601FormatStyle(includingFractionalSeconds: false).format(date)
}

/// Builds a sync over a store and a harness client.
@MainActor
private func makeSync(
    harness: ScreensHarness,
    accountID: String,
    now: @escaping @Sendable () -> Date = { Date() }
) -> (LibrarySync, LibraryStore) {
    let store = LibraryStore(
        accountID: accountID,
        supportDirectory: harness.supportDirectory,
        log: quietLog()
    )
    let connection = ServerConnection(
        address: harness.server.baseURL,
        apiKey: "k",
        clientName: "hearthsound-ios-test"
    )
    let sync = LibrarySync(
        native: NativeAPI(connection: connection, http: harness.client),
        rest: RestClient(connection: connection, http: harness.client),
        store: store,
        clock: harness.clock,
        now: now
    )
    return (sync, store)
}

/// Reads the next stored value from a page stream.
@MainActor
private func pageValue<V: Codable & Equatable & Sendable>(
    _ store: LibraryStore,
    _ type: V.Type,
    key: PageKey
) async -> V? {
    var iterator = store.page(type, key: key).makeAsyncIterator()
    return await iterator.next() ?? nil
}

/// Reads the stored album and artist statuses.
@MainActor
private func currentStatuses(_ store: LibraryStore) async -> [String: EntityStatus] {
    var iterator = store.entityStatuses().makeAsyncIterator()
    return await iterator.next() ?? [:]
}

@Suite("LibrarySync M3")
struct M3SyncTests {
    /// The Recently Added window keeps albums created within seven days and
    /// drops albums without a creation date.
    @MainActor
    @Test func recentlyAddedWindow() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let albums = [
            Album(id: "al_recent", title: "Recent"),
            Album(id: "al_old", title: "Old"),
            Album(id: "al_missing", title: "Missing"),
            Album(id: "al_edge", title: "Edge"),
        ]
        let created: [String: Date] = [
            "al_recent": now.addingTimeInterval(-24 * 60 * 60),
            "al_old": now.addingTimeInterval(-8 * 24 * 60 * 60),
            "al_edge": now.addingTimeInterval(-7 * 24 * 60 * 60),
        ]
        let kept = LibrarySync.withinRecentlyAddedWindow(albums, created: created, now: now)
        #expect(kept.map(\.id) == ["al_recent", "al_edge"])
    }

    /// Recently Added pages by 500 and stops at the first page without a recent
    /// album.
    @MainActor
    @Test func recentlyAddedStopsAtFirstPageWithoutRecentAlbum() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recent = stamp(now.addingTimeInterval(-3600))
        let old = stamp(now.addingTimeInterval(-30 * 24 * 60 * 60))
        let harness = try ScreensHarness { request in
            guard request.path == "/rest/getAlbumList2" else { return json("{}", status: 404) }
            let offset = Int(form(request)["offset"] ?? "0") ?? 0
            var rows: [String] = []
            if offset == 0 {
                for index in 0..<500 {
                    let created = index == 0 ? recent : old
                    let date = index == 0 ? "al_recent" : "al_old_\(index)"
                    rows.append("{\"id\":\"\(date)\",\"name\":\"Album \(index)\",\"created\":\"\(created)\"}")
                }
            } else {
                for index in 500..<1000 {
                    rows.append("{\"id\":\"al_old_\(index)\",\"name\":\"Album \(index)\",\"created\":\"\(old)\"}")
                }
            }
            return restEnvelope("\"albumList2\":{\"album\":[\(rows.joined(separator: ","))]}")
        }
        defer { harness.shutdown() }
        let (sync, store) = makeSync(harness: harness, accountID: "acct-recent", now: { now })
        defer { store.erase() }

        let error = await sync.refresh(.homeList(.recentlyAdded))
        #expect(error == nil)
        let offsets = harness.server.requests
            .filter { $0.path == "/rest/getAlbumList2" }
            .map { form($0)["offset"] }
        #expect(offsets == ["0", "500"])
        #expect(harness.server.requests.first.map { form($0)["type"] } == "newest")

        let shelf = await pageValue(store, HomeShelf.self, key: .homeList(.recentlyAdded))
        #expect(shelf?.items.map(\.entityID) == ["al_recent"])
    }

    /// Random albums are one request of 500, never paged into a second draw.
    @MainActor
    @Test func randomAlbumsIsOneRequest() async throws {
        let harness = try ScreensHarness { request in
            guard request.path == "/rest/getAlbumList2" else { return json("{}", status: 404) }
            var rows: [String] = []
            for index in 0..<500 {
                rows.append("{\"id\":\"al_r\(index)\",\"name\":\"Album \(index)\"}")
            }
            return restEnvelope("\"albumList2\":{\"album\":[\(rows.joined(separator: ","))]}")
        }
        defer { harness.shutdown() }
        let (sync, store) = makeSync(harness: harness, accountID: "acct-random")
        defer { store.erase() }

        let error = await sync.refresh(.albumList(.sorted(.random)))
        #expect(error == nil)
        let requests = harness.server.requests.filter { $0.path == "/rest/getAlbumList2" }
        #expect(requests.count == 1)
        #expect(form(requests[0])["type"] == "random")
        #expect(form(requests[0])["size"] == "500")
        #expect(form(requests[0])["offset"] == "0")

        let stored = await pageValue(store, [Album].self, key: .albums(.sorted(.random)))
        #expect(stored?.count == 500)
    }

    /// Liked albums and liked artists share one starred request that stores
    /// both full lists.
    @MainActor
    @Test func likedShelvesShareOneStarredRequest() async throws {
        let body = """
            {"subsonic-response":{"status":"ok","version":"1.16.1","starred2":{
              "artist":[{"id":"ar_1","name":"Band"}],
              "album":[{"id":"al_1","name":"Record","artist":"Band"}]
            }}}
            """
        let harness = try ScreensHarness { request in
            guard request.path == "/rest/getStarred2" else { return json("{}", status: 404) }
            return StubResponse(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: .chunks([.init(Data(body.utf8), delay: .milliseconds(60))])
            )
        }
        defer { harness.shutdown() }
        let (sync, store) = makeSync(harness: harness, accountID: "acct-starred")
        defer { store.erase() }

        async let albumsResult = sync.refresh(.home(.likedAlbums))
        async let artistsResult = sync.refresh(.home(.likedArtists))
        let results = await (albumsResult, artistsResult)
        #expect(results.0 == nil)
        #expect(results.1 == nil)
        #expect(harness.server.requests.filter { $0.path == "/rest/getStarred2" }.count == 1)

        let albumsShelf = await pageValue(store, HomeShelf.self, key: .home(.likedAlbums))
        let artistsShelf = await pageValue(store, HomeShelf.self, key: .home(.likedArtists))
        #expect(albumsShelf?.items.map(\.entityID) == ["al_1"])
        #expect(artistsShelf?.items.map(\.entityID) == ["ar_1"])
    }

    /// Random songs are one draw of 100 stored in the random collection.
    @MainActor
    @Test func randomSongsIsOneDraw() async throws {
        let harness = try ScreensHarness { request in
            guard request.path == "/rest/getRandomSongs" else { return json("{}", status: 404) }
            return restEnvelope("""
                "randomSongs":{"song":[
                  {"id":"tr_1","title":"One","artist":"Band","contentType":"audio/flac","duration":180},
                  {"id":"tr_2","title":"Two","artist":"Band","contentType":"","duration":200}
                ]}
                """)
        }
        defer { harness.shutdown() }
        let (sync, store) = makeSync(harness: harness, accountID: "acct-random-songs")
        defer { store.erase() }

        let error = await sync.refresh(.home(.randomSongs))
        #expect(error == nil)
        let requests = harness.server.requests.filter { $0.path == "/rest/getRandomSongs" }
        #expect(requests.count == 1)
        #expect(form(requests[0])["size"] == "100")
        #expect(form(requests[0])["musicFolderId"] == "1")
        #expect(store.songs(in: .random)?.map(\.id) == ["tr_1", "tr_2"])
    }

    /// A rating and a library change made while the album list is on its way
    /// survive the older answer, and the next answer applies again.
    @MainActor
    @Test func listAnswerKeepsChangeMadeMeanwhile() async throws {
        let isChanging = Locked(false)
        let harness = try ScreensHarness { request in
            guard request.path == "/rest/getAlbumList2" else { return json("{}", status: 404) }
            isChanging.set(true)
            return restEnvelope("""
                "albumList2":{"album":[
                  {"id":"al_1","name":"Rated","userRating":0,"hearthsound":{"inLibrary":true}},
                  {"id":"al_2","name":"Other","userRating":3,"hearthsound":{"inLibrary":true}}
                ]}
                """)
        }
        defer { harness.shutdown() }
        let (sync, store) = makeSync(harness: harness, accountID: "acct-meanwhile")
        defer { store.erase() }
        await store.saveStatuses([
            "al_1": EntityStatus(feedback: Feedback(rating: 4), inLibrary: true),
            "al_saved": EntityStatus(inLibrary: true),
        ])

        // The change happens after the request left and before its answer is stored.
        sync.unsettledIDs = { isChanging.get() ? ["al_1", "al_saved"] : [] }
        #expect(await sync.refresh(.albums) == nil)
        var statuses = await currentStatuses(store)
        #expect(statuses["al_1"]?.feedback == Feedback(rating: 4))
        #expect(statuses["al_saved"]?.inLibrary == true)
        #expect(statuses["al_2"]?.feedback == Feedback(rating: 3))

        sync.unsettledIDs = { [] }
        #expect(await sync.refresh(.albums) == nil)
        statuses = await currentStatuses(store)
        #expect(statuses["al_1"]?.feedback == Feedback())
        #expect(statuses["al_saved"]?.inLibrary == false)
    }

    /// Most Played and Highest Rated page by 500 to the end of the list.
    @MainActor
    @Test func mostPlayedPagesToTheEnd() async throws {
        let harness = try ScreensHarness { request in
            guard request.path == "/rest/getAlbumList2" else { return json("{}", status: 404) }
            let offset = Int(form(request)["offset"] ?? "0") ?? 0
            let count = offset == 0 ? 500 : 30
            var rows: [String] = []
            for index in 0..<count {
                rows.append("{\"id\":\"al_p\(offset + index)\",\"name\":\"Album \(offset + index)\"}")
            }
            return restEnvelope("\"albumList2\":{\"album\":[\(rows.joined(separator: ","))]}")
        }
        defer { harness.shutdown() }
        let (sync, store) = makeSync(harness: harness, accountID: "acct-played")
        defer { store.erase() }

        let error = await sync.refresh(.homeList(.mostPlayed))
        #expect(error == nil)
        let requests = harness.server.requests.filter { $0.path == "/rest/getAlbumList2" }
        #expect(requests.count == 2)
        #expect(requests.map { form($0)["type"] } == ["frequent", "frequent"])
        #expect(requests.map { form($0)["offset"] } == ["0", "500"])
        let shelf = await pageValue(store, HomeShelf.self, key: .homeList(.mostPlayed))
        #expect(shelf?.items.count == 530)
    }

    /// A Recently Added shelf keeps only the week's arrivals in its 20 cards.
    @MainActor
    @Test func recentlyAddedShelfKeepsWeekOnly() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recent = stamp(now.addingTimeInterval(-3600))
        let old = stamp(now.addingTimeInterval(-30 * 24 * 60 * 60))
        let harness = try ScreensHarness { request in
            guard request.path == "/rest/getAlbumList2" else { return json("{}", status: 404) }
            return restEnvelope("""
                "albumList2":{"album":[
                  {"id":"al_new","name":"New","created":"\(recent)"},
                  {"id":"al_old","name":"Old","created":"\(old)"}
                ]}
                """)
        }
        defer { harness.shutdown() }
        let (sync, store) = makeSync(harness: harness, accountID: "acct-shelf", now: { now })
        defer { store.erase() }

        let error = await sync.refresh(.home(.recentlyAdded))
        #expect(error == nil)
        let shelf = await pageValue(store, HomeShelf.self, key: .home(.recentlyAdded))
        #expect(shelf?.items.map(\.entityID) == ["al_new"])
    }
}

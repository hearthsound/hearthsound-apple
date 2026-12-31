// SPDX-License-Identifier: MPL-2.0
// LibrarySyncTests: changed-playlist refresh, failed-refresh data retention,
// playlist and library change events.
import Foundation
import HSEvents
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

/// Counts queue requests for one source.
@MainActor
private func queueCount(_ server: StubServer, source: String) -> Int {
    server.requests.filter {
        $0.path == "/api/v1/library/queue" && $0.queryValue("source") == source
    }.count
}

/// Counts playlist list requests.
@MainActor
private func playlistRequestCount(_ server: StubServer) -> Int {
    server.requests.filter { $0.path == "/rest/getPlaylists" }.count
}

/// Builds the playlist list envelope with the given change markers.
private func playlistsEnvelope(firstChanged: String, firstName: String = "One") -> StubResponse {
    restEnvelope("""
        "playlists":{"playlist":[
          {"id":"pl_1","name":"\(firstName)","songCount":1,"duration":10,"changed":"\(firstChanged)"},
          {"id":"pl_2","name":"Two","songCount":1,"duration":10,"changed":"c2"}
        ]}
        """)
}

/// A queue answer with one stored song per source.
private func queueAnswer(source: String) -> StubResponse {
    json("""
        {"source":"\(source)","startIndex":0,"items":[
          {"id":"tr_\(source)","title":"Song","coverArt":"tr_1","availability":"local","liked":false,"disliked":false}
        ]}
        """)
}

/// An availability answer that keeps every asked song in the library.
private func availabilityAnswer(_ request: StubRequest) -> StubResponse {
    let rows = request.formValues
        .filter { $0.name == "id" }
        .map { entry in #"{"id":"\#(entry.value)","state":"local","inLibrary":true}"# }
        .joined(separator: ",")
    return restEnvelope(#""availabilities":{"availability":[\#(rows)]}"#)
}

/// Collects the latest values a stream yielded.
private final class Latest<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    private var task: Task<Void, Never>?

    /// Starts consuming.
    init(_ stream: AsyncStream<Value>) {
        task = Task { [weak self] in
            for await value in stream {
                guard let self else { return }
                self.lock.withLock { self.values.append(value) }
            }
        }
    }

    /// The values received so far.
    var all: [Value] {
        lock.withLock { values }
    }

    /// Stops consuming.
    func cancel() {
        task?.cancel()
    }
}

@Suite("LibrarySync")
struct LibrarySyncTests {
    /// Checks that a full refresh reads only changed playlists again.
    @MainActor
    @Test func onlyChangedPlaylistsAreReadAgain() async throws {
        let firstChanged = Locked("c1")
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/rest/getPlaylists":
                return playlistsEnvelope(firstChanged: firstChanged.get())
            case "/rest/getAlbumList2":
                return restEnvelope(#""albumList2":{"album":[]}"#)
            case "/rest/getArtists":
                return restEnvelope(#""artists":{"index":[]}"#)
            case "/api/v1/me/recently-played":
                return json(#"{"items":[]}"#)
            case "/api/v1/library/queue":
                return queueAnswer(source: request.queryValue("source") ?? "")
            case "/rest/hsGetAvailability":
                return availabilityAnswer(request)
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }

        let store = LibraryStore(
            accountID: "acct-sync",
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
            clock: harness.clock
        )

        sync.refreshAll()
        await poll {
            store.songs(in: .playlist("pl_1"))?.isEmpty == false
                && store.songs(in: .playlist("pl_2"))?.isEmpty == false
                && store.songs(in: .liked)?.isEmpty == false
        }
        #expect(queueCount(harness.server, source: "playlist:pl_1") == 1)
        #expect(queueCount(harness.server, source: "playlist:pl_2") == 1)
        #expect(queueCount(harness.server, source: "liked") == 1)
        #expect(playlistRequestCount(harness.server) == 1)

        // A second run with unchanged markers reads no playlist's songs again.
        sync.refreshAll()
        await poll { queueCount(harness.server, source: "liked") == 2 }
        #expect(queueCount(harness.server, source: "playlist:pl_1") == 1)
        #expect(queueCount(harness.server, source: "playlist:pl_2") == 1)
        #expect(playlistRequestCount(harness.server) == 2)

        // Changing one marker reads only that playlist's songs again.
        firstChanged.set("c1b")
        sync.refreshAll()
        await poll { queueCount(harness.server, source: "playlist:pl_1") == 2 }
        await poll { queueCount(harness.server, source: "liked") == 3 }
        #expect(queueCount(harness.server, source: "playlist:pl_2") == 1)
        #expect(playlistRequestCount(harness.server) == 3)
        store.erase()
    }

    /// Checks that a failed refresh leaves the stored lists as they were.
    @MainActor
    @Test func failedRefreshKeepsData() async throws {
        let harness = try ScreensHarness { _ in
            json(#"{"type":"https://hearthsound.app/problems/internal","title":"Internal","status":500,"code":"internal"}"#, status: 500)
        }
        defer { harness.shutdown() }

        let store = LibraryStore(
            accountID: "acct-sync",
            supportDirectory: harness.supportDirectory,
            log: quietLog()
        )
        defer { store.erase() }
        let p1 = Playlist(id: "pl_1", name: "One", songCount: 1, duration: 10, changed: "c1")
        let kept = Song(id: "tr_kept", title: "Kept", availability: .local)
        await store.replacePlaylists([p1])
        await store.replaceSongs([kept], in: .playlist("pl_1"), revision: "c1")
        let playlistsStream = Latest(store.playlists())
        defer { playlistsStream.cancel() }
        await poll { playlistsStream.all.last == .some([p1]) }

        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let sync = LibrarySync(
            native: NativeAPI(connection: connection, http: harness.client),
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )
        let error = await sync.refresh(.playlists)
        #expect(error == .server(status: 500))
        #expect(store.songs(in: .playlist("pl_1")) == [kept])
        #expect(store.revision(of: .playlist("pl_1")) == "c1")
        #expect(playlistsStream.all.last == .some([p1]))
    }

    /// Checks a playlist change event refreshes the playlists and that
    /// playlist's songs.
    @MainActor
    @Test func playlistChangedEventRefreshesPlaylist() async throws {
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/rest/getPlaylists":
                return playlistsEnvelope(firstChanged: "c2", firstName: "Renamed")
            case "/api/v1/library/queue":
                return queueAnswer(source: request.queryValue("source") ?? "")
            case "/rest/hsGetAvailability":
                return availabilityAnswer(request)
            default:
                return json(#"{"items":[]}"#)
            }
        }
        defer { harness.shutdown() }

        let store = LibraryStore(
            accountID: "acct-sync",
            supportDirectory: harness.supportDirectory,
            log: quietLog()
        )
        defer { store.erase() }
        let old = Song(id: "tr_old", title: "Old", availability: .local)
        await store.replacePlaylists([Playlist(id: "pl_1", name: "One", changed: "c1")])
        await store.replaceSongs([old], in: .playlist("pl_1"), revision: "c1")

        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let sync = LibrarySync(
            native: NativeAPI(connection: connection, http: harness.client),
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )
        sync.apply(.playlistChanged(id: "pl_1"))
        await poll { store.songs(in: .playlist("pl_1"))?.first?.id == "tr_playlist:pl_1" }
        #expect(queueCount(harness.server, source: "playlist:pl_1") == 1)
        #expect(store.revision(of: .playlist("pl_1")) == "c2")
        #expect(harness.server.requests.filter { $0.path == "/rest/getPlaylists" }.count == 1)

        // An event that echoes a change already stored reads the list, not the songs again.
        #expect(await sync.refreshPlaylist("pl_1", onlyIfChanged: true) == nil)
        #expect(harness.server.requests.filter { $0.path == "/rest/getPlaylists" }.count == 2)
        #expect(queueCount(harness.server, source: "playlist:pl_1") == 1)
    }

    /// Checks library change events are coalesced into one refresh two seconds
    /// after the last event.
    @MainActor
    @Test func libraryChangedEventIsDebounced() async throws {
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/rest/getPlaylists":
                return restEnvelope(#""playlists":{"playlist":[]}"#)
            case "/rest/getAlbumList2":
                return restEnvelope(#""albumList2":{"album":[]}"#)
            case "/rest/getArtists":
                return restEnvelope(#""artists":{"index":[]}"#)
            case "/api/v1/library/queue":
                return queueAnswer(source: request.queryValue("source") ?? "")
            case "/rest/hsGetAvailability":
                return availabilityAnswer(request)
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }

        let store = LibraryStore(
            accountID: "acct-sync",
            supportDirectory: harness.supportDirectory,
            log: quietLog()
        )
        defer { store.erase() }
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let sync = LibrarySync(
            native: NativeAPI(connection: connection, http: harness.client),
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )

        sync.apply(.libraryChanged)
        await waitForDeadline(harness.clock, after: 2)
        sync.apply(.libraryChanged)
        try? await Task.sleep(for: .milliseconds(20))
        await waitForDeadline(harness.clock, after: 2)
        harness.clock.advance(by: .seconds(1))
        #expect(queueCount(harness.server, source: "liked") == 0)
        harness.clock.advance(by: .seconds(1))
        await poll { queueCount(harness.server, source: "liked") == 1 }
        await poll {
            harness.server.requests.contains { $0.path == "/rest/getArtists" }
                && harness.server.requests.contains { $0.path == "/rest/getAlbumList2" }
        }
        #expect(queueCount(harness.server, source: "liked") == 1)
    }

    /// Checks album paging keeps the first copy of a duplicate and advances by
    /// the rows the server sent, including a row without an id.
    @MainActor
    @Test func albumPagesKeepEveryAlbumOnce() async throws {
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/rest/getAlbumList2":
                let offset = Int(request.formValues.first { $0.name == "offset" }?.value ?? "0") ?? 0
                var rows: [String] = []
                if offset == 0 {
                    for index in 0..<500 {
                        if index == 100 {
                            rows.append(#"{"name":"No Id","artist":"Nobody"}"#)
                        } else {
                            rows.append("{\"id\":\"al_\(index)\",\"name\":\"Album \(index)\",\"artist\":\"Band\"}")
                        }
                    }
                } else {
                    rows.append(#"{"id":"al_0","name":"Album 0","artist":"Band"}"#)
                    rows.append(#"{"id":"al_last","name":"Last","artist":"Band"}"#)
                }
                return restEnvelope("\"albumList2\":{\"album\":[\(rows.joined(separator: ","))]}")
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }

        let store = LibraryStore(
            accountID: "acct-sync",
            supportDirectory: harness.supportDirectory,
            log: quietLog()
        )
        defer { store.erase() }
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let sync = LibrarySync(
            native: NativeAPI(connection: connection, http: harness.client),
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )
        let error = await sync.refresh(.albums)
        #expect(error == nil)

        let albumStream = Latest(store.albums(byArtist: nil))
        defer { albumStream.cancel() }
        await poll {
            guard let page = albumStream.all.last ?? nil else { return false }
            return page.count == 500
        }
        let albums = try #require(albumStream.all.last ?? nil)
        #expect(albums.count == 500)
        #expect(Set(albums.map(\.id)).count == 500)
        #expect(albums.first?.id == "al_0")
        #expect(albums.last?.id == "al_last")
        let offsets = harness.server.requests
            .filter { $0.path == "/rest/getAlbumList2" }
            .compactMap { $0.formValues.first { $0.name == "offset" }?.value }
        #expect(offsets == ["0", "500"])
    }

    /// Checks a failing playlist list does not stop the rest of a full refresh.
    @MainActor
    @Test func playlistFailureStillRefreshesTheRest() async throws {
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/rest/getPlaylists":
                return json(
                    #"{"type":"https://hearthsound.app/problems/internal","title":"Internal","status":500,"code":"internal"}"#,
                    status: 500
                )
            case "/rest/getAlbumList2":
                return restEnvelope(#""albumList2":{"album":[]}"#)
            case "/rest/getArtists":
                return restEnvelope(#""artists":{"index":[]}"#)
            case "/api/v1/me/recently-played":
                return json(#"{"items":[]}"#)
            case "/api/v1/library/queue":
                return queueAnswer(source: request.queryValue("source") ?? "")
            case "/rest/hsGetAvailability":
                return availabilityAnswer(request)
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }

        let store = LibraryStore(
            accountID: "acct-sync",
            supportDirectory: harness.supportDirectory,
            log: quietLog()
        )
        defer { store.erase() }
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let sync = LibrarySync(
            native: NativeAPI(connection: connection, http: harness.client),
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )

        sync.refreshAll()
        await poll {
            harness.server.requests.contains { $0.path == "/rest/getAlbumList2" }
        }
        #expect(playlistRequestCount(harness.server) == 1)
        #expect(queueCount(harness.server, source: "liked") == 1)
        #expect(harness.server.requests.contains { $0.path == "/rest/getArtists" })
    }

    /// Checks a rejected key on the playlist list reports it once and stops the run.
    @MainActor
    @Test func playlistUnauthorizedStopsRefresh() async throws {
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/api/v1/me/recently-played":
                return json(#"{"items":[]}"#)
            case "/rest/getPlaylists":
                return json(
                    #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated"}"#,
                    status: 401,
                    headers: ["Content-Type": "application/problem+json"]
                )
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }

        let store = LibraryStore(
            accountID: "acct-sync",
            supportDirectory: harness.supportDirectory,
            log: quietLog()
        )
        defer { store.erase() }
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let sync = LibrarySync(
            native: NativeAPI(connection: connection, http: harness.client),
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )
        let unauthorized = Locked(0)
        sync.onUnauthorized = { unauthorized.update { $0 += 1 } }

        sync.refreshAll()
        await poll { unauthorized.get() == 1 }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(unauthorized.get() == 1)
        #expect(playlistRequestCount(harness.server) == 1)
        #expect(queueCount(harness.server, source: "liked") == 0)
        #expect(!harness.server.requests.contains { $0.path == "/rest/getArtists" })
        #expect(!harness.server.requests.contains { $0.path == "/rest/getAlbumList2" })
    }

    /// Checks stopping the sync ends pending refreshes and ignores later work.
    @MainActor
    @Test func stoppedSyncMakesNoFurtherRequests() async throws {
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/rest/getPlaylists":
                return restEnvelope(#""playlists":{"playlist":[]}"#)
            case "/rest/getAlbumList2":
                return restEnvelope(#""albumList2":{"album":[]}"#)
            case "/rest/getArtists":
                return restEnvelope(#""artists":{"index":[]}"#)
            case "/api/v1/me/recently-played":
                return json(#"{"items":[]}"#)
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }

        let store = LibraryStore(
            accountID: "acct-sync",
            supportDirectory: harness.supportDirectory,
            log: quietLog()
        )
        defer { store.erase() }
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let sync = LibrarySync(
            native: NativeAPI(connection: connection, http: harness.client),
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )

        sync.apply(.libraryChanged)
        await waitForDeadline(harness.clock, after: 2)
        sync.stop()
        harness.clock.advance(by: .seconds(3))
        sync.refreshAll()
        sync.apply(.playlistChanged(id: "pl_1"))
        let error = await sync.refresh(.recent)
        #expect(error == nil)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(harness.server.requests.isEmpty)
    }

    /// A song that comes in through a playlist queue takes its library
    /// membership from the availability answer, not the queue's default.
    @MainActor
    @Test func playlistQueueSongTakesLibraryMembershipFromAvailability() async throws {
        let harness = try ScreensHarness { request in
            switch request.path {
            case "/rest/getPlaylists":
                return playlistsEnvelope(firstChanged: "c1")
            case "/api/v1/library/queue":
                return json("""
                    {"source":"\(request.queryValue("source") ?? "")","startIndex":0,"items":[
                      {"id":"tr_queue","title":"Song","coverArt":"tr_1","availability":"local","liked":false,"disliked":false}
                    ]}
                    """)
            case "/rest/hsGetAvailability":
                return restEnvelope(
                    #""availabilities":{"availability":[{"id":"tr_queue","state":"remote","inLibrary":false}]}"#
                )
            default:
                return json("{}", status: 404)
            }
        }
        defer { harness.shutdown() }

        let store = LibraryStore(
            accountID: "acct-sync",
            supportDirectory: harness.supportDirectory,
            log: quietLog()
        )
        defer { store.erase() }
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let sync = LibrarySync(
            native: NativeAPI(connection: connection, http: harness.client),
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )

        let error = await sync.refresh(.songs(.playlist("pl_1")))
        #expect(error == nil)
        let stored = store.songs(in: .playlist("pl_1"))?.first
        #expect(stored?.inLibrary == false)
        #expect(harness.server.requests.contains {
            $0.path == "/rest/hsGetAvailability" &&
                $0.formValues.contains { $0.name == "id" && $0.value == "tr_queue" }
        })
    }
}

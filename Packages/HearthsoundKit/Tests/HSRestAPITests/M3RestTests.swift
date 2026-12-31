// SPDX-License-Identifier: MPL-2.0
// M3RestTests: the M3 REST calls: album and artist orders, genres, starred
// entities, discovery, random songs, feedback writes and their failures.
import Foundation
import HSModel
import HSRestAPI
import HSTestSupport
import HSTransport
import Testing

/// A quiet log for tests.
private func quietLog() -> HSLog {
    HSLog { _, _ in }
}

/// A successful Subsonic envelope around a body.
private func envelope(_ body: String) -> StubResponse {
    StubResponse.data(
        Data("{\"subsonic-response\":{\"status\":\"ok\",\"version\":\"1.16.1\",\(body)}}".utf8),
        status: 200,
        headers: ["Content-Type": "application/json"]
    )
}

/// The form fields of one request, keyed by name.
private func form(_ request: StubRequest) -> [String: String] {
    Dictionary(request.formValues.map { ($0.name, $0.value) }, uniquingKeysWith: { _, new in new })
}

/// The values of one repeated form field, in order.
private func values(_ request: StubRequest, _ name: String) -> [String] {
    request.formValues.filter { $0.name == name }.map(\.value)
}

/// Builds a REST client against a stub server.
private func makeClient(_ server: StubServer) -> (RestClient, HTTPClient) {
    let client = HTTPClient(log: quietLog())
    let rest = RestClient(
        connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
        http: client
    )
    return (rest, client)
}

@Suite("HSRestAPI M3")
struct M3RestTests {
    /// Playlists keep the vendor covers, generator and expiry.
    @Test func playlistVendorFields() async throws {
        let server = StubServer { _ in
            envelope("""
                "playlists":{"playlist":[
                  {"id":"pl_1","name":"Mix","songCount":3,"duration":42,"changed":"c1",
                   "hearthsound":{"temporary":true,"expiresAt":1700000000000,"generatedBy":"ListenBrainz",
                                  "covers":["al_1","tr_2"]}},
                  {"id":"pl_2","name":"Plain","songCount":1,"duration":2,"changed":"c2"}
                ]}
                """)
        }
        defer { server.stop() }
        let (rest, client) = makeClient(server)
        defer { client.invalidate() }
        let playlists = try await rest.playlists()
        #expect(playlists.count == 2)
        #expect(playlists[0].covers == ["al_1", "tr_2"])
        #expect(playlists[0].generatedBy == "ListenBrainz")
        #expect(playlists[0].expiresAt == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(playlists[1].covers.isEmpty)
        #expect(playlists[1].generatedBy == nil)
        #expect(playlists[1].expiresAt == nil)
    }

    /// Every album order sends its list type, the year order its bounds, the
    /// genre order its genre, and creation dates and library membership map.
    @Test func albumOrdersAndCreatedDates() async throws {
        let server = StubServer { _ in
            envelope("""
                "albumList2":{"album":[
                  {"id":"al_1","name":"Whole","artist":"Band","displayArtist":"The Band","version":"Deluxe",
                   "year":2001,"sortName":"Whole","created":"2026-12-20T10:00:00Z",
                   "artists":[{"id":"ar_1","name":"Band"}],
                   "hearthsound":{"availability":"local","inLibrary":false,"disliked":false}},
                  {"id":"al_2","name":"Fraction","artist":"Band","created":"2026-12-21T10:00:00.500Z"}
                ]}
                """)
        }
        defer { server.stop() }
        let (rest, client) = makeClient(server)
        defer { client.invalidate() }

        let page = try await rest.albums(.sorted(.year), offset: 20, count: 10)
        #expect(page.albums.count == 2)
        #expect(page.albums[0].inLibrary == false)
        #expect(page.albums[1].inLibrary == true)
        #expect(page.created["al_1"] == Date(timeIntervalSince1970: 1_797_760_800))
        #expect(page.created["al_2"] == Date(timeIntervalSince1970: 1_797_847_200.5))

        let orders: [(AlbumOrder, String)] = [
            (.sorted(.name), "alphabeticalByName"),
            (.sorted(.artist), "alphabeticalByArtist"),
            (.sorted(.newest), "newest"),
            (.sorted(.recent), "recent"),
            (.sorted(.frequent), "frequent"),
            (.sorted(.highest), "highest"),
            (.sorted(.starred), "starred"),
            (.sorted(.random), "random"),
        ]
        for (order, _) in orders {
            _ = try await rest.albums(order, offset: 0, count: 5)
        }
        _ = try await rest.albums(.genre("hip hop"), offset: 0, count: 5)

        let requests = server.requests.filter { $0.path == "/rest/getAlbumList2" }
        #expect(requests.count == orders.count + 2)
        #expect(form(requests[0])["type"] == "byYear")
        #expect(form(requests[0])["fromYear"] == "9999")
        #expect(form(requests[0])["toYear"] == "1")
        #expect(form(requests[0])["size"] == "10")
        #expect(form(requests[0])["offset"] == "20")
        #expect(form(requests[0])["musicFolderId"] == "1")
        for (index, (_, type)) in orders.enumerated() {
            let fields = form(requests[index + 1])
            #expect(fields["type"] == type)
            #expect(fields["genre"] == nil)
        }
        let genreFields = form(requests[requests.count - 1])
        #expect(genreFields["type"] == "byGenre")
        #expect(genreFields["genre"] == "hip hop")
    }

    /// Artist sorts send sort only for added and played, genres map their
    /// value and counts, and starred lists map albums and artists.
    @Test func artistSortsGenresAndStarred() async throws {
        let server = StubServer { request in
            switch request.path {
            case "/rest/getArtists":
                return envelope("""
                    "artists":{"index":[
                      {"name":"B","artist":[{"id":"ar_1","name":"Band",
                        "hearthsound":{"availability":"local","inLibrary":false,"disliked":false}}]}
                    ]}
                    """)
            case "/rest/getGenres":
                return envelope("""
                    "genres":{"genre":[
                      {"value":"rock","songCount":12,"albumCount":3},
                      {"value":"","songCount":1,"albumCount":0},
                      {"songCount":4,"albumCount":1}
                    ]}
                    """)
            case "/rest/getStarred2":
                return envelope("""
                    "starred2":{
                      "artist":[{"id":"ar_1","name":"Band","starred":"2026-01-01T00:00:00Z",
                        "hearthsound":{"availability":"local","inLibrary":true,"disliked":false}}],
                      "album":[{"id":"al_1","name":"Record","artist":"Band","created":"2026-12-20T10:00:00Z",
                        "hearthsound":{"availability":"local","inLibrary":true,"disliked":false}}],
                      "song":[{"id":"tr_1","title":"Song"}]
                    }
                    """)
            default:
                return StubResponse(status: 404)
            }
        }
        defer { server.stop() }
        let (rest, client) = makeClient(server)
        defer { client.invalidate() }

        let name = try await rest.artists().artists
        #expect(name.count == 1)
        #expect(name[0].inLibrary == false)
        _ = try await rest.artists(sort: .added)
        _ = try await rest.artists(sort: .played)

        let genres = try await rest.genres()
        #expect(genres.count == 1)
        #expect(genres[0] == Genre(name: "rock", songCount: 12, albumCount: 3))

        let starred = try await rest.starred()
        #expect(starred.albums.map(\.id) == ["al_1"])
        #expect(starred.artists.map(\.id) == ["ar_1"])
        #expect(starred.artists[0].indexTitle == "#")

        let artistRequests = server.requests.filter { $0.path == "/rest/getArtists" }
        #expect(artistRequests.count == 3)
        #expect(form(artistRequests[0])["sort"] == nil)
        #expect(form(artistRequests[1])["sort"] == "added")
        #expect(form(artistRequests[2])["sort"] == "played")
        #expect(form(artistRequests[0])["musicFolderId"] == "1")
        #expect(form(server.requests.first { $0.path == "/rest/getGenres" }!)["musicFolderId"] == "1")
    }

    /// Album and artist rows carry a like, dislike, rating and library
    /// membership that map to one status in every listing they appear in.
    @Test func entityStatusesMapInListings() async throws {
        let server = StubServer { request in
            switch request.path {
            case "/rest/getAlbumList2":
                return envelope("""
                    "albumList2":{"album":[
                      {"id":"al_1","name":"Record","artist":"Band","starred":"2026-01-01T00:00:00Z",
                       "userRating":4,"hearthsound":{"availability":"local","inLibrary":true,"disliked":false}},
                      {"id":"al_2","name":"No Opinion","artist":"Band","hearthsound":{"inLibrary":false}}
                    ]}
                    """)
            case "/rest/getArtists":
                return envelope("""
                    "artists":{"index":[
                      {"name":"B","artist":[{"id":"ar_1","name":"Band","starred":"2026-01-01T00:00:00Z",
                        "userRating":4,"hearthsound":{"availability":"local","inLibrary":true,"disliked":false}}]}
                    ]}
                    """)
            case "/rest/getStarred2":
                return envelope("""
                    "starred2":{
                      "artist":[{"id":"ar_1","name":"Band","starred":"2026-01-01T00:00:00Z",
                        "userRating":4,"hearthsound":{"availability":"local","inLibrary":true,"disliked":false}}],
                      "album":[{"id":"al_1","name":"Record","artist":"Band","starred":"2026-01-01T00:00:00Z",
                        "userRating":4,"hearthsound":{"availability":"local","inLibrary":true,"disliked":false}}]
                    }
                    """)
            default:
                return StubResponse(status: 404)
            }
        }
        defer { server.stop() }
        let (rest, client) = makeClient(server)
        defer { client.invalidate() }

        let liked = EntityStatus(feedback: Feedback(isLiked: true, rating: 4), inLibrary: true)
        let page = try await rest.albums()
        #expect(page.statuses["al_1"] == liked)
        #expect(page.statuses["al_2"] == EntityStatus(inLibrary: false))

        let list = try await rest.artists()
        #expect(list.statuses["ar_1"] == liked)

        let starred = try await rest.starred()
        #expect(starred.statuses["al_1"] == liked)
        #expect(starred.statuses["ar_1"] == liked)
    }

    /// Discovery calls map albums and the seed artist, and random songs map
    /// their vendor member and fall back when it is absent.
    @Test func discoveryAndRandomSongs() async throws {
        let seedEmpty = Locked(false)
        let server = StubServer { request in
            switch request.path {
            case "/rest/hsGetRecommendedAlbums":
                return envelope("""
                    "recommendedAlbums":{"album":[
                      {"id":"al_rec","name":"Recommended","artist":"Band","userRating":4,
                       "hearthsound":{"availability":"local","inLibrary":true,"disliked":false}}
                    ]}
                    """)
            case "/rest/hsGetSimilarArtistAlbums":
                let name = seedEmpty.get() ? "" : "The Band"
                return envelope("""
                    "similarArtistAlbums":{
                      "seedArtist":{"id":"ar_seed","name":"\(name)"},
                      "album":[{"id":"al_sim","name":"Similar","artist":"Other"}]
                    }
                    """)
            case "/rest/getRandomSongs":
                return envelope("""
                    "randomSongs":{"song":[
                      {"id":"tr_1","title":"Liked","artist":"Alpha","artistId":"ar_1","album":"Record","albumId":"al_1",
                       "duration":200,"contentType":"audio/flac","explicitStatus":"explicit","starred":"2026-01-01T00:00:00Z",
                       "userRating":4,"artists":[{"id":"ar_1","name":"Alpha"},{"id":"ar_2","name":"Beta"}],
                       "hearthsound":{"availability":"cached","inLibrary":false,"disliked":true}},
                      {"id":"tr_2","title":"Bare","artist":"Gamma","artistId":"ar_3","album":"","albumId":"",
                       "contentType":"","unknown":true},
                      {"id":"tr_3","title":"Local File","artists":[],"artist":"Delta","artistId":"",
                       "contentType":"audio/mpeg"}
                    ]}
                    """)
            default:
                return StubResponse(status: 404)
            }
        }
        defer { server.stop() }
        let (rest, client) = makeClient(server)
        defer { client.invalidate() }

        let recommended = try await rest.recommendedAlbums(count: 20)
        #expect(recommended.albums.map(\.id) == ["al_rec"])
        #expect(recommended.statuses["al_rec"] == EntityStatus(feedback: Feedback(rating: 4), inLibrary: true))

        let similar = try await rest.similarArtistAlbums(count: 100)
        #expect(similar.albums.map(\.id) == ["al_sim"])
        #expect(similar.seedName == "The Band")
        #expect(similar.statuses["al_sim"] == EntityStatus())
        seedEmpty.set(true)
        let unnamed = try await rest.similarArtistAlbums(count: 20)
        #expect(unnamed.seedName == nil)

        let songs = try await rest.randomSongs(count: 100)
        #expect(songs.count == 3)
        let first = songs[0]
        #expect(first.id == "tr_1")
        #expect(first.artists == [ArtistCredit(id: "ar_1", name: "Alpha"), ArtistCredit(id: "ar_2", name: "Beta")])
        #expect(first.albumID == "al_1")
        #expect(first.albumTitle == "Record")
        #expect(first.duration == 200)
        #expect(first.availability == .cached)
        #expect(!first.inLibrary)
        #expect(first.isExplicit)
        #expect(first.feedback == Feedback(isLiked: true, isDisliked: true, rating: 4))
        let second = songs[1]
        #expect(second.artists == [ArtistCredit(id: "ar_3", name: "Gamma")])
        #expect(second.albumID == nil)
        #expect(second.albumTitle == nil)
        #expect(second.availability == .remote)
        #expect(second.feedback == Feedback())
        let third = songs[2]
        #expect(third.artists == [ArtistCredit(id: "", name: "Delta")])
        #expect(third.availability == .local)
        #expect(!third.isExplicit)

        let reqs = server.requests
        #expect(form(reqs[0])["size"] == "20")
        #expect(form(reqs[1])["size"] == "100")
        let randomRequest = try #require(reqs.first { $0.path == "/rest/getRandomSongs" })
        #expect(form(randomRequest)["size"] == "100")
        #expect(form(randomRequest)["musicFolderId"] == "1")
    }

    /// Feedback and library writes send the matching parameters and endpoints.
    @Test func feedbackAndLibraryWrites() async throws {
        let server = StubServer { request in
            if request.path == "/rest/setRating" {
                return envelope("")
            }
            return envelope(#""bulkResult":{"applied":["tr_1"],"failed":[]}"#)
        }
        defer { server.stop() }
        let (rest, client) = makeClient(server)
        defer { client.invalidate() }

        try await rest.setFeedback(id: "tr_1", value: .like)
        try await rest.setFeedback(id: "tr_1", value: .dislike)
        try await rest.setFeedback(id: "tr_1", value: .none)
        try await rest.setInLibrary(true, id: "tr_1")
        try await rest.setInLibrary(false, id: "tr_1")
        try await rest.setRating(4, id: "tr_1")
        try await rest.setRating(0, id: "tr_1")

        let paths = server.requests.map(\.path)
        #expect(paths == [
            "/rest/hsSetFeedback", "/rest/hsSetFeedback", "/rest/hsSetFeedback",
            "/rest/hsSave", "/rest/hsUnsave", "/rest/setRating", "/rest/setRating",
        ])
        let feedbackValues = server.requests.prefix(3).map { form($0)["value"] }
        #expect(feedbackValues == ["like", "dislike", "none"])
        #expect(server.requests.prefix(5).allSatisfy { values($0, "id") == ["tr_1"] })
        #expect(server.requests[5].formValues.contains { $0.name == "rating" && $0.value == "4" })
        #expect(server.requests[6].formValues.contains { $0.name == "rating" && $0.value == "0" })
    }

    /// A refused id in a bulk answer surfaces its reason as an invalid error.
    @Test func bulkFailureThrowsInvalid() async throws {
        let server = StubServer { _ in
            envelope(#""bulkResult":{"applied":[],"failed":[{"id":"tr_1","reason":"not allowed"}]}"#)
        }
        defer { server.stop() }
        let (rest, client) = makeClient(server)
        defer { client.invalidate() }

        var caught: HSError?
        do {
            try await rest.setFeedback(id: "tr_1", value: .like)
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .invalid(detail: "not allowed"))

        caught = nil
        do {
            try await rest.setInLibrary(true, id: "tr_2")
        } catch let error as HSError {
            caught = error
        }
        // Another id's failure is not this request's failure.
        #expect(caught == nil)
    }
}

/// A small thread-safe box for test state.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    /// Creates a box.
    init(_ value: Value) {
        self.value = value
    }

    /// Returns the current value.
    func get() -> Value {
        lock.withLock { value }
    }

    /// Replaces the value.
    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }
}

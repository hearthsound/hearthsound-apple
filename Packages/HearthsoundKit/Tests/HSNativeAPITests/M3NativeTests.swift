// SPDX-License-Identifier: MPL-2.0
// M3NativeTests: multi-kind search, album and artist pages, top songs and
// library song orders.
import Foundation
import HSModel
import HSNativeAPI
import HSTestSupport
import HSTransport
import Testing

/// A quiet log for tests.
private func quietLog() -> HSLog {
    HSLog { _, _ in }
}

/// A JSON response.
private func jsonResponse(_ text: String, status: Int = 200) -> StubResponse {
    StubResponse.data(
        Data(text.utf8),
        status: status,
        headers: ["Content-Type": "application/json"]
    )
}

/// Builds a native API client against a stub server.
private func makeAPI(_ server: StubServer) -> (NativeAPI, HTTPClient) {
    let client = HTTPClient(log: quietLog())
    let api = NativeAPI(
        connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
        http: client
    )
    return (api, client)
}

@Suite("HSNativeAPI M3")
struct M3NativeTests {
    /// Search sends every asked kind, the cursor and a bounded limit, and maps
    /// all three kinds with their scores.
    @Test func searchMapsAllKindsAndCursor() async throws {
        let server = StubServer { _ in
            jsonResponse("""
                {
                  "tracks":[
                    {"id":"tr_1","title":"Amber Song","artists":[{"id":"ar_1","name":"Band"}],
                     "albumId":"al_1","albumTitle":"Record","durationMs":180500,
                     "availability":"local","inLibrary":true,"liked":true,"disliked":false,
                     "rating":4,"hasImage":true,"score":0.5,"explicit":true}
                  ],
                  "albums":[
                    {"id":"al_1","title":"Amber Record","hasImage":true,"inLibrary":false,
                     "score":1.0,"displayArtist":"The Band","edition":"","year":0,
                     "albumType":"ep","artistId":"ar_1"}
                  ],
                  "artists":[
                    {"id":"ar_1","name":"Amber Band","hasImage":true,"inLibrary":true,"score":0.75}
                  ],
                  "nextCursor":"cur-2",
                  "incomplete":true,
                  "unknown":"field"
                }
                """)
        }
        defer { server.stop() }
        let (api, client) = makeAPI(server)
        defer { client.invalidate() }

        let page = try await api.search(
            "amber",
            kinds: [.artists, .albums, .tracks],
            limit: 30,
            cursor: "cur-1"
        )
        #expect(page.incomplete)
        #expect(page.nextCursor == "cur-2")
        #expect(page.scores["tr_1"] == 0.5)
        #expect(page.scores["al_1"] == 1.0)
        #expect(page.scores["ar_1"] == 0.75)
        #expect(page.songs.count == 1)
        let song = try #require(page.songs.first)
        #expect(song.feedback == Feedback(isLiked: true, isDisliked: false, rating: 4))
        #expect(song.isExplicit)
        #expect(song.duration == 180.5)
        #expect(page.albums.count == 1)
        let album = try #require(page.albums.first)
        #expect(album.title == "Amber Record")
        #expect(album.artistLine == "The Band")
        #expect(album.edition == nil)
        #expect(album.year == nil)
        #expect(album.albumType == "ep")
        #expect(!album.inLibrary)
        #expect(album.artistIDs == ["ar_1"])
        #expect(page.artists.count == 1)
        #expect(page.artists.first?.name == "Amber Band")
        #expect(page.artists.first?.indexTitle == "#")

        let first = try #require(server.requests.first)
        #expect(first.path == "/api/v1/search")
        #expect(first.queryValue("q") == "amber")
        #expect(first.queryValue("kinds") == "artists,albums,tracks")
        #expect(first.queryValue("limit") == "30")
        #expect(first.queryValue("cursor") == "cur-1")

        // An omitted cursor is not sent and the limit is clamped.
        _ = try await api.search("amber", kinds: [.tracks], limit: 500)
        let second = try #require(server.requests.dropFirst().first)
        #expect(second.queryValue("kinds") == "tracks")
        #expect(second.queryValue("limit") == "60")
        #expect(second.queryValue("cursor") == nil)
    }

    /// An album page maps its details, feedback, more-by-artist shelf and
    /// tracks, and a missing album answers notFound.
    @Test func albumPageMapping() async throws {
        let server = StubServer { _ in
            jsonResponse("""
                {
                  "id":"al_1","title":"Record","albumType":"album","artists":[{"id":"ar_1","name":"Band"}],
                  "genres":["rock"],"hasImage":true,"inLibrary":true,"liked":true,"disliked":false,
                  "tracks":[
                    {"id":"tr_1","title":"One","artists":[{"id":"ar_1","name":"Band"}],
                     "albumId":"al_1","albumTitle":"Record","durationMs":180500,
                     "availability":"local","inLibrary":true,"liked":false,"disliked":false,
                     "hasImage":true,"score":1.0,"explicit":false}
                  ],
                  "moreByArtist":[
                    {"id":"al_2","title":"Other","hasImage":false,"inLibrary":true,"score":1.0,"year":1999}
                  ],
                  "complete":false,"displayArtist":"The Band","durationMs":600000,
                  "edition":"Deluxe","rating":5,"releaseDate":"2001-04-05","trackCount":10,"year":2001
                }
                """)
        }
        defer { server.stop() }
        let (api, client) = makeAPI(server)
        defer { client.invalidate() }

        let page = try await api.albumPage(id: "al_1")
        let detail = page.detail
        #expect(detail.id == "al_1")
        #expect(detail.title == "Record")
        #expect(detail.edition == "Deluxe")
        #expect(detail.artistLine == "The Band")
        #expect(detail.artists == [ArtistCredit(id: "ar_1", name: "Band")])
        #expect(detail.releaseDate == "2001-04-05")
        #expect(detail.year == 2001)
        #expect(detail.albumType == "album")
        #expect(detail.trackCount == 10)
        #expect(detail.duration == 600)
        #expect(detail.inLibrary)
        #expect(detail.feedback == Feedback(isLiked: true, isDisliked: false, rating: 5))
        #expect(detail.moreByArtist.map(\.id) == ["al_2"])
        #expect(detail.moreByArtist.first?.year == 1999)
        #expect(!detail.isComplete)
        #expect(page.songs.map(\.id) == ["tr_1"])
        #expect(page.songs.first?.duration == 180.5)

        #expect(server.requests.first?.path == "/api/v1/albums/al_1")

        // A missing album maps to notFound.
        let missing = StubServer { _ in
            StubResponse.data(
                Data(#"{"type":"https://hearthsound.app/problems/not-found","title":"Not Found","status":404,"code":"not-found"}"#.utf8),
                status: 404,
                headers: ["Content-Type": "application/problem+json"]
            )
        }
        defer { missing.stop() }
        let (missingAPI, missingClient) = makeAPI(missing)
        defer { missingClient.invalidate() }
        var caught: HSError?
        do {
            _ = try await missingAPI.albumPage(id: "al_missing")
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .notFound)
    }

    /// An artist page maps its biography, links, discography, similar artists
    /// and top songs, and top songs request the asked limit.
    @Test func artistPageAndTopSongs() async throws {
        let server = StubServer { request in
            if request.path == "/api/v1/artists/ar_1" {
                return jsonResponse("""
                    {
                      "id":"ar_1","name":"Band","sortName":"Band","links":[{"kind":"homepage","url":"https://example.com"}],
                      "hasImage":false,"inLibrary":true,"liked":false,"disliked":true,"biography":"",
                      "topTracks":[
                        {"id":"tr_1","title":"Top","artists":[{"id":"ar_1","name":"Band"}],
                         "availability":"local","inLibrary":true,"liked":false,"disliked":false,
                         "hasImage":false,"score":1.0,"rating":2}
                      ],
                      "albums":[
                        {"id":"al_1","title":"Record","hasImage":true,"inLibrary":true,"score":1.0,
                         "albumType":"single","year":2001}
                      ],
                      "similarArtists":[
                        {"id":"ar_2","name":"Other","hasImage":false,"inLibrary":false,"score":1.0}
                      ],
                      "rating":3,"complete":true
                    }
                    """)
            }
            if request.path == "/api/v1/artists/ar_1/top-tracks" {
                return jsonResponse("""
                    {"tracks":[
                      {"id":"tr_9","title":"Nine","artists":[],"availability":"remote","inLibrary":false,
                       "liked":false,"disliked":false,"hasImage":false,"score":1.0}
                    ]}
                    """)
            }
            return jsonResponse("{}", status: 404)
        }
        defer { server.stop() }
        let (api, client) = makeAPI(server)
        defer { client.invalidate() }

        let page = try await api.artistPage(id: "ar_1")
        let detail = page.detail
        #expect(detail.id == "ar_1")
        #expect(detail.name == "Band")
        #expect(detail.biography == nil)
        #expect(detail.links == [ArtistLink(kind: "homepage", url: "https://example.com")])
        #expect(detail.feedback == Feedback(isLiked: false, isDisliked: true, rating: 3))
        #expect(detail.albums.map(\.id) == ["al_1"])
        #expect(detail.albums.first?.albumType == "single")
        #expect(detail.similarArtists.map(\.id) == ["ar_2"])
        #expect(detail.similarArtists.first?.inLibrary == false)
        #expect(detail.isComplete)
        #expect(page.topSongs.map(\.id) == ["tr_1"])
        #expect(page.topSongs.first?.feedback.rating == 2)

        let top = try await api.songs(in: .artistTop("ar_1"))
        #expect(top.map(\.id) == ["tr_9"])
        let preview = try await api.songs(in: .artistPreview("ar_1"))
        #expect(preview.map(\.id) == ["tr_9"])

        let topRequests = server.requests.filter { $0.path == "/api/v1/artists/ar_1/top-tracks" }
        #expect(topRequests.count == 2)
        #expect(topRequests[0].queryValue("limit") == "100")
        #expect(topRequests[1].queryValue("limit") == "5")
    }

    /// Library songs send the sort or genre to the queue, and a random set
    /// belongs to the REST client.
    @Test func librarySongSortsAndGenres() async throws {
        let server = StubServer { _ in
            jsonResponse("""
                {"source":"songs","startIndex":0,"items":[
                  {"id":"tr_1","title":"One","coverArt":"tr_1","availability":"local","liked":false,"disliked":false}
                ]}
                """)
        }
        defer { server.stop() }
        let (api, client) = makeAPI(server)
        defer { client.invalidate() }

        _ = try await api.songs(in: .library(.sorted(.artist)))
        _ = try await api.songs(in: .library(.genre("rock")))
        _ = try await api.songs(in: .library(.sorted(.title)))

        let requests = server.requests
        #expect(requests.count == 3)
        #expect(requests.allSatisfy { $0.path == "/api/v1/library/queue" })
        #expect(requests[0].queryValue("source") == "songs")
        #expect(requests[0].queryValue("sort") == "artist")
        #expect(requests[0].queryValue("genre") == nil)
        #expect(requests[1].queryValue("source") == "songs")
        #expect(requests[1].queryValue("genre") == "rock")
        #expect(requests[1].queryValue("sort") == nil)
        #expect(requests[2].queryValue("sort") == "title")

        var caught: HSError?
        do {
            _ = try await api.songs(in: .random)
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .invalid(detail: nil))
        #expect(server.requests.count == 3)
    }
}

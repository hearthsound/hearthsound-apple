// SPDX-License-Identifier: MPL-2.0
// LibraryNativeTests: library queue, album page, recently played and record recent mapping.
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

/// JSON response data.
private func jsonData(_ text: String) -> Data {
    Data(text.utf8)
}

/// A JSON response.
private func jsonResponse(_ text: String, status: Int = 200) -> StubResponse {
    StubResponse.data(
        jsonData(text),
        status: status,
        headers: ["Content-Type": "application/json"]
    )
}

@Suite("HSNativeAPI library")
struct LibraryNativeTests {
    /// Checks the queue endpoint maps items, turns the joined artist into one
    /// credit, marks cover images and keeps unknown answer fields harmless.
    @Test func queueMapping() async throws {
        let server = StubServer { _ in
            jsonResponse("""
                {
                  "source":"playlist:pl_1",
                  "startIndex":0,
                  "unknown":"field",
                  "items":[
                    {"id":"tr_1","title":"One","artist":"Alpha, Beta","artistId":"ar_1",
                     "album":"Record","albumId":"al_1","duration":181,"availability":"remote",
                     "coverArt":"al_1","liked":true,"disliked":false,"rating":4,"newField":1},
                    {"id":"tr_2","title":"Two","coverArt":"tr_2","availability":"local",
                     "liked":false,"disliked":false,"artist":null,"artistId":null,
                     "album":null,"albumId":null,"duration":null}
                  ]
                }
                """)
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let api = NativeAPI(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let songs = try await api.songs(in: .playlist("pl_1"))
        #expect(songs.count == 2)
        let first = songs[0]
        #expect(first.id == "tr_1")
        #expect(first.title == "One")
        #expect(first.artists == [ArtistCredit(id: "ar_1", name: "Alpha, Beta")])
        #expect(first.albumID == "al_1")
        #expect(first.albumTitle == "Record")
        #expect(first.duration == 181)
        #expect(first.availability == .remote)
        #expect(first.hasImage)
        #expect(first.feedback == Feedback(isLiked: true, isDisliked: false, rating: 4))
        let second = songs[1]
        #expect(second.artists.isEmpty)
        #expect(second.albumID == nil)
        #expect(second.availability == .local)

        let request = try #require(server.requests.first)
        #expect(request.path == "/api/v1/library/queue")
        #expect(request.queryValue("source") == "playlist:pl_1")
    }

    /// Checks liked and artist collections use the queue endpoint's own keys.
    @Test func collectionKeys() async throws {
        let server = StubServer { request in
            jsonResponse("""
                {"source":"\(request.queryValue("source") ?? "")","startIndex":0,"items":[{"id":"tr_9","title":"Nine","coverArt":"tr_9","availability":"local","liked":true,"disliked":false}]}
                """)
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let api = NativeAPI(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        _ = try await api.songs(in: .liked)
        _ = try await api.songs(in: .artist("ar_7"))
        let sources = server.requests.compactMap { $0.queryValue("source") }
        #expect(sources == ["liked", "artist:ar_7"])
    }

    /// Checks an album read goes through the album page and maps its tracks.
    @Test func albumMapping() async throws {
        let server = StubServer { _ in
            jsonResponse("""
                {
                  "id":"al_1","title":"Record","artists":[],"genres":[],"hasImage":true,
                  "inLibrary":true,"liked":false,"disliked":false,"moreByArtist":[],"complete":true,
                  "tracks":[
                    {"id":"tr_1","title":"One","artists":[{"id":"ar_1","name":"Artist"}],
                     "albumId":"al_1","albumTitle":"Record","durationMs":180500,
                     "availability":"local","inLibrary":true,"liked":false,"disliked":false,
                     "hasImage":true,"score":1,"explicit":true,"extra":"ignored"}
                  ]
                }
                """)
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let api = NativeAPI(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let songs = try await api.songs(in: .album("al_1"))
        #expect(songs.count == 1)
        let song = try #require(songs.first)
        #expect(song.id == "tr_1")
        #expect(song.title == "One")
        #expect(song.albumID == "al_1")
        #expect(song.duration == 180.5)
        #expect(song.artists == [ArtistCredit(id: "ar_1", name: "Artist")])
        #expect(song.isExplicit)
        #expect(song.hasImage)
        let request = try #require(server.requests.first)
        #expect(request.path == "/api/v1/albums/al_1")
    }

    /// Checks recent items map albums, artists and playlists and skip stations
    /// and unknown kinds.
    @Test func recentMapping() async throws {
        let server = StubServer { _ in
            jsonResponse("""
                {
                  "unknown":"field",
                  "items":[
                    {"kind":"album","playedAt":1700000003000,
                     "album":{"id":"al_1","title":"Record","hasImage":true,"inLibrary":true,"score":1,"displayArtist":"The Band","artistId":"ar_1","edition":"Deluxe","year":2001}},
                    {"kind":"artist","playedAt":1700000002000,
                     "artist":{"id":"ar_1","name":"The Band","hasImage":false,"inLibrary":true,"score":1}},
                    {"kind":"playlist","playedAt":1700000001000,
                     "playlist":{"id":"pl_1","name":"Mix","songCount":4,"covers":["al_1"]}},
                    {"kind":"station","playedAt":1700000000000},
                    {"kind":"podcast","playedAt":1699999999000},
                    {"kind":"album","playedAt":1699999998000}
                  ]
                }
                """)
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let api = NativeAPI(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let items = try await api.recentItems()
        #expect(items.count == 3)
        #expect(items[0].kind == .album)
        #expect(items[0].itemID == "al_1")
        #expect(items[0].title == "Record")
        #expect(items[0].subtitle == "The Band")
        #expect(items[0].playedAt == Date(timeIntervalSince1970: 1_700_000_003))
        #expect(items[0].edition == "Deluxe")
        #expect(items[0].year == 2001)
        #expect(items[1].kind == .artist)
        #expect(items[1].itemID == "ar_1")
        #expect(items[1].title == "The Band")
        #expect(items[2].kind == .playlist)
        #expect(items[2].itemID == "pl_1")
        #expect(items[2].title == "Mix")
        #expect(items[2].covers == ["al_1"])
        #expect(items[2].songCount == 4)
        let request = try #require(server.requests.first)
        #expect(request.path == "/api/v1/me/recently-played")
        #expect(request.queryValue("limit") == "100")
    }

    /// Checks recording a recent item sends the matching kind and id.
    @Test func recordRecentMapping() async throws {
        let server = StubServer { _ in
            StubResponse(status: 204, headers: [:], body: .data(Data()))
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let api = NativeAPI(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let sources: [PlaySource] = [
            .playlist("pl_1"),
            .album("al_1"),
            .artist("ar_1"),
            .track("tr_1"),
        ]
        for source in sources {
            try await api.recordRecent(source)
        }
        #expect(server.requests.count == 4)
        let expected: [(String, String)] = [
            ("playlist", "pl_1"),
            ("album", "al_1"),
            ("artist", "ar_1"),
            ("track", "tr_1"),
        ]
        for (index, request) in server.requests.enumerated() {
            #expect(request.method == "POST")
            #expect(request.path == "/api/v1/me/recently-played")
            let body = try #require(request.bodyString)
            let object = try #require(
                try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
            )
            #expect(object["kind"] as? String == expected[index].0)
            #expect(object["id"] as? String == expected[index].1)
        }
    }

    /// Checks a missing playlist answers notFound.
    @Test func queueNotFound() async throws {
        let server = StubServer { _ in
            StubResponse.data(
                jsonData(#"{"type":"https://hearthsound.app/problems/not-found","title":"Not Found","status":404,"code":"not-found"}"#),
                status: 404,
                headers: ["Content-Type": "application/problem+json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let api = NativeAPI(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        var caught: HSError?
        do {
            _ = try await api.songs(in: .playlist("pl_missing"))
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .notFound)
    }
}

// SPDX-License-Identifier: MPL-2.0
// LibraryRestTests: playlist, album and artist list mapping against a stub server.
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

/// JSON response data.
private func jsonData(_ text: String) -> Data {
    Data(text.utf8)
}

/// A successful Subsonic envelope around a body.
private func envelope(_ body: String) -> StubResponse {
    StubResponse.data(
        jsonData("{\"subsonic-response\":{\"status\":\"ok\",\"version\":\"1.16.1\",\(body)}}"),
        status: 200,
        headers: ["Content-Type": "application/json"]
    )
}

@Suite("HSRestAPI library")
struct LibraryRestTests {
    /// Checks playlists map, keep the raw change string, drop rows without an
    /// id and ignore unknown fields.
    @Test func playlistsMapping() async throws {
        let server = StubServer { _ in
            envelope("""
                "playlists":{"playlist":[
                  {"id":"pl_1","name":"Mix","songCount":3,"duration":420.5,"changed":"2026-01-02T03:04:05Z","unknownField":{"x":1}},
                  {"name":"No Id","songCount":1},
                  {"id":"pl_2","name":"Odd","songCount":1,"duration":12,"unknown":42}
                ]}
                """)
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let playlists = try await rest.playlists()
        #expect(playlists.count == 2)
        let first = try #require(playlists.first)
        #expect(first.id == "pl_1")
        #expect(first.name == "Mix")
        #expect(first.songCount == 3)
        #expect(first.duration == 420.5)
        #expect(first.changed == "2026-01-02T03:04:05Z")
        #expect(playlists[1].id == "pl_2")
        #expect(playlists[1].changed == "")
        let request = try #require(server.requests.first)
        #expect(request.path == "/rest/getPlaylists")
    }

    /// Checks album pages request the alphabetical list and map edition,
    /// sort name and artist ids.
    @Test func albumsMapping() async throws {
        let server = StubServer { _ in
            envelope("""
                "albumList2":{"album":[
                  {"id":"al_1","name":"Second","artist":"Displayed","displayArtist":"Displayed Artist",
                   "version":"Deluxe","year":2001,"sortName":"Second Sort","extra":"ignored",
                   "artists":[{"id":"ar_1","name":"One"},{"id":"ar_2","name":"Two"}]},
                  {"id":"al_2","name":"Zero Year","artist":"","version":"","year":0,"artists":[]},
                  {"name":"No Id","artist":"Nobody"},
                  {"id":"al_3","name":"Unknown Fields","unknown":true}
                ]}
                """)
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let page = try await rest.albums(offset: 10, count: 25)
        #expect(page.rowCount == 4)
        let albums = page.albums
        #expect(albums.count == 3)
        let first = try #require(albums.first)
        #expect(first.id == "al_1")
        #expect(first.title == "Second")
        #expect(first.artistLine == "Displayed Artist")
        #expect(first.edition == "Deluxe")
        #expect(first.year == 2001)
        #expect(first.sortName == "Second Sort")
        #expect(first.artistIDs == ["ar_1", "ar_2"])
        let second = albums[1]
        #expect(second.edition == nil)
        #expect(second.year == nil)
        #expect(second.artistIDs.isEmpty)
        let third = albums[2]
        #expect(third.title == "Unknown Fields")
        #expect(third.artistLine == "")

        let request = try #require(server.requests.first)
        #expect(request.path == "/rest/getAlbumList2")
        let form = Dictionary(request.formValues.map { ($0.name, $0.value) }, uniquingKeysWith: { _, new in new })
        #expect(form["type"] == "alphabeticalByName")
        #expect(form["size"] == "25")
        #expect(form["offset"] == "10")
        #expect(form["musicFolderId"] == "1")
    }

    /// Checks the artist index flattens into rows carrying the index name.
    @Test func artistsMapping() async throws {
        let server = StubServer { _ in
            envelope("""
                "artists":{"ignoredArticles":"The","index":[
                  {"name":"B","artist":[{"id":"ar_1","name":"Band","unknown":1},{"name":"No Id"}]},
                  {"name":"#","artist":[{"id":"ar_2","name":"29"}]}
                ]}
                """)
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let artists = try await rest.artists().artists
        #expect(artists == [
            Artist(id: "ar_1", name: "Band", indexTitle: "B"),
            Artist(id: "ar_2", name: "29", indexTitle: "#"),
        ])
        let request = try #require(server.requests.first)
        #expect(request.path == "/rest/getArtists")
        let form = Dictionary(request.formValues.map { ($0.name, $0.value) }, uniquingKeysWith: { _, new in new })
        #expect(form["musicFolderId"] == "1")
    }

    /// Checks a failed envelope maps to the matching error.
    @Test func failureMapping() async throws {
        let server = StubServer { _ in
            StubResponse.data(
                jsonData("""
                    {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":40,"message":"Wrong username or password"}}}
                    """),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        var caught: HSError?
        do {
            _ = try await rest.playlists()
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .unauthorized)
    }
}

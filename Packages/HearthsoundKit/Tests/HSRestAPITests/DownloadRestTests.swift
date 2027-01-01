// SPDX-License-Identifier: MPL-2.0
// DownloadRestTests: download requests and download source listings against a stub server.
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

@Suite("Download requests")
struct DownloadRestTests {
    /// Checks download and transcode requests carry the download timeout and follow the cellular setting.
    @Test func downloadRequests() async throws {
        let server = StubServer { _ in envelope("") }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        var rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let raw = rest.downloadRequest(id: "tr_1")
        #expect(raw.url?.path == "/rest/download")
        #expect(raw.url?.query?.contains("id=tr_1") == true)
        #expect(raw.timeoutInterval == 120)
        #expect(raw.allowsExpensiveNetworkAccess == false)

        let transcode = rest.transcodeDownloadRequest(id: "tr_1", limitsToStereo: false)
        #expect(transcode.url?.path == "/rest/stream")
        #expect(transcode.url?.query?.contains("format=opus") == true)
        #expect(transcode.url?.query?.contains("maxBitRate=256") == true)
        #expect(transcode.timeoutInterval == 120)

        let stereo = rest.transcodeDownloadRequest(id: "tr_1", limitsToStereo: true)
        #expect(stereo.url?.path == "/rest/getTranscodeStream")
        #expect(stereo.timeoutInterval == 120)

        rest.allowsCellularDownloads = { true }
        #expect(rest.downloadRequest(id: "tr_1").allowsExpensiveNetworkAccess == true)
        #expect(rest.transcodeDownloadRequest(id: "tr_1", limitsToStereo: false).allowsExpensiveNetworkAccess == true)
    }

    /// Checks album, playlist and liked listings map stored files and songs without one.
    @Test func filesFromSources() async throws {
        let server = StubServer { request in
            switch request.path {
            case "/rest/getAlbum":
                return envelope("""
                    "album":{"id":"al_1","song":[
                      {"id":"tr_1","title":"One","artist":"Band","duration":30,"contentType":"audio/flac","suffix":"flac","size":400,"unknown":1},
                      {"id":"tr_2","title":"Cloud","artist":"Band","duration":30}
                    ]}
                    """)
            case "/rest/getPlaylist":
                return envelope("""
                    "playlist":{"id":"pl_1","name":"Mix","entry":[
                      {"id":"tr_3","title":"Three","artist":"Band","duration":30,"contentType":"audio/mpeg","suffix":"mp3","size":120}
                    ]}
                    """)
            case "/rest/getStarred2":
                return envelope("""
                    "starred2":{"song":[
                      {"id":"tr_4","title":"Liked","artist":"Band","duration":30,"contentType":"audio/wav","suffix":"wav","size":900,"channelCount":2}
                    ]}
                    """)
            default:
                return StubResponse.data(Data(), status: 404)
            }
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let album = try await rest.files(in: .album("al_1"))
        #expect(album.map(\.song.id) == ["tr_1", "tr_2"])
        #expect(album[0].file?.suffix == "flac")
        #expect(album[0].file?.size == 400)
        #expect(album[1].file == nil)

        let playlist = try await rest.files(in: .playlist("pl_1"))
        #expect(playlist.map(\.song.id) == ["tr_3"])
        #expect(playlist[0].file?.contentType == "audio/mpeg")

        let liked = try await rest.files(in: .liked)
        #expect(liked.map(\.song.id) == ["tr_4"])
        #expect(liked[0].file?.channels == 2)

        // The liked listing asks for every folder.
        let likedRequest = try #require(server.requests.last)
        #expect(likedRequest.path == "/rest/getStarred2")
        #expect(!likedRequest.query.contains { $0.name == "musicFolderId" })

        await #expect(throws: HSError.self) {
            _ = try await rest.files(in: .songs)
        }
    }
}

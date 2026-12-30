// SPDX-License-Identifier: MPL-2.0
// SavedQueueTests: getPlayQueueByIndex and savePlayQueueByIndex mapping with answers from the test server.
import Foundation
import HSModel
import HSRestAPI
import HSTestSupport
import HSTransport
import Testing

/// A REST client over a stub server answering one body.
///
/// - Parameter body: The JSON answer.
/// - Returns: The client, its server and its HTTP client, to stop after the test.
private func queueClient(_ body: String) -> (RestClient, StubServer, HTTPClient) {
    let server = StubServer { _ in
        StubResponse.data(Data(body.utf8), status: 200, headers: ["Content-Type": "application/json"])
    }
    let client = HTTPClient(log: HSLog { _, _ in })
    let rest = RestClient(
        connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
        http: client
    )
    return (rest, server, client)
}

/// The mapping of the saved play queue endpoints.
@Suite("Saved Queue REST")
struct SavedQueueRestTests {
    /// The real two-song answer saved by another client: the second song, at 42.5 seconds.
    @Test func savedQueueFromTheTestServer() async throws {
        let body = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","type":"hearthsound","serverVersion":"0.7.2","openSubsonic":true,"playQueueByIndex":{"currentIndex":1,"position":42500,"username":"admin","changed":"2026-12-30T10:46:28.319Z","changedBy":"otherclient","entry":[{"id":"tr_01mb3835m0ewrr8pzz1etmtrrp","parent":"al_01mb3835kxeyxa0b1ec14mddt3","isDir":false,"title":"Tone flac","album":"Formats","artist":"Test Tones","track":1,"year":0,"genre":"","coverArt":"al_01mb3835kxeyxa0b1ec14mddt3","size":23738,"contentType":"audio/flac","suffix":"flac","duration":30,"bitRate":4,"bitDepth":16,"samplingRate":44100,"channelCount":1,"path":"Test Tones/Formats/01 Tone flac.flac","discNumber":0,"created":"2026-12-30T10:31:51.168Z","albumId":"al_01mb3835kxeyxa0b1ec14mddt3","artistId":"ar_01mb3835kxeyxa0b1ebxzd1s69","type":"music","mediaType":"song","isVideo":false,"bpm":0,"comment":"","sortName":"tone flac","musicBrainzId":"","isrc":[],"genres":[],"artists":[{"id":"ar_01mb3835kxeyxa0b1ebxzd1s69","name":"Test Tones","hearthsound":{"availability":"local","inLibrary":true,"disliked":false}}],"displayArtist":"Test Tones","albumArtists":[{"id":"ar_01mb3835kxeyxa0b1ebxzd1s69","name":"Test Tones","hearthsound":{"availability":"local","inLibrary":true,"disliked":false}}],"displayAlbumArtist":"Test Tones","contributors":[],"displayComposer":"","moods":[],"explicitStatus":"","playCount":2,"played":"2026-12-30T10:33:35.998Z","starred":"2026-12-30T10:31:52.531Z","replayGain":{"trackGain":0,"albumGain":0,"trackPeak":0,"albumPeak":0,"baseGain":0},"works":[],"movements":[],"groupings":[],"hearthsound":{"availability":"local","inLibrary":true,"disliked":false,"quality":{"format":"flac","bitrateKbps":4,"sampleRate":44100,"bitDepth":16,"lossless":true}}},{"id":"tr_01mb3835m4e7vbp9wpb7fk0r05","parent":"al_01mb3835kxeyxa0b1ec14mddt3","isDir":false,"title":"Tone mp3","album":"Formats","artist":"Test Tones","track":2,"year":0,"genre":"","coverArt":"al_01mb3835kxeyxa0b1ec14mddt3","size":481188,"contentType":"audio/mpeg","suffix":"mp3","duration":30,"bitRate":128,"bitDepth":0,"samplingRate":44100,"channelCount":1,"path":"Test Tones/Formats/02 Tone mp3.mp3","discNumber":0,"created":"2026-12-30T10:31:51.172Z","albumId":"al_01mb3835kxeyxa0b1ec14mddt3","artistId":"ar_01mb3835kxeyxa0b1ebxzd1s69","type":"music","mediaType":"song","isVideo":false,"bpm":0,"comment":"","sortName":"tone mp3","musicBrainzId":"","isrc":[],"genres":[],"artists":[{"id":"ar_01mb3835kxeyxa0b1ebxzd1s69","name":"Test Tones","hearthsound":{"availability":"local","inLibrary":true,"disliked":false}}],"displayArtist":"Test Tones","albumArtists":[{"id":"ar_01mb3835kxeyxa0b1ebxzd1s69","name":"Test Tones","hearthsound":{"availability":"local","inLibrary":true,"disliked":false}}],"displayAlbumArtist":"Test Tones","contributors":[],"displayComposer":"","moods":[],"explicitStatus":"","playCount":2,"played":"2026-12-30T10:34:06.187Z","starred":"2026-12-30T10:31:52.531Z","replayGain":{"trackGain":0,"albumGain":0,"trackPeak":0,"albumPeak":0,"baseGain":0},"works":[],"movements":[],"groupings":[],"hearthsound":{"availability":"local","inLibrary":true,"disliked":false,"quality":{"format":"mpeg","bitrateKbps":128,"sampleRate":44100,"lossless":false}}}]}}}
        """
        let (rest, server, client) = queueClient(body)
        defer {
            server.stop()
            client.invalidate()
        }
        let saved = try #require(try await rest.savedQueue())
        #expect(saved.songs.count == 2)
        #expect(saved.songs.map(\.title) == ["Tone flac", "Tone mp3"])
        #expect(saved.songs[0].id == "tr_01mb3835m0ewrr8pzz1etmtrrp")
        #expect(saved.songs[0].availability == .local)
        #expect(saved.songs[0].inLibrary)
        #expect(saved.songs[0].feedback.isLiked)
        #expect(saved.songs[0].albumTitle == "Formats")
        #expect(saved.songs[1].title == "Tone mp3")
        #expect(saved.currentIndex == 1)
        #expect(saved.position == 42.5)
        #expect(saved.changedBy == "otherclient")
    }

    /// An account with no saved queue gets nil.
    @Test func noSavedQueueIsNil() async throws {
        let body = #"{"subsonic-response":{"status":"ok","version":"1.16.1","type":"hearthsound","serverVersion":"0.7.2","openSubsonic":true}}"#
        let (rest, server, client) = queueClient(body)
        defer {
            server.stop()
            client.invalidate()
        }
        #expect(try await rest.savedQueue() == nil)
    }

    /// A saved index past the end answers the last song at the start.
    @Test func indexPastTheEndStartsTheLastSong() async throws {
        let body = #"{"subsonic-response":{"status":"ok","playQueueByIndex":{"currentIndex":7,"position":9000,"entry":[{"id":"tr_1","title":"One","duration":30,"contentType":"audio/flac","suffix":"flac","hearthsound":{"availability":"local","inLibrary":true}},{"id":"tr_2","title":"Two","duration":40,"contentType":"audio/flac","suffix":"flac","hearthsound":{"availability":"local","inLibrary":true}}]}}}"#
        let (rest, server, client) = queueClient(body)
        defer {
            server.stop()
            client.invalidate()
        }
        let saved = try #require(try await rest.savedQueue())
        #expect(saved.songs.map(\.id) == ["tr_1", "tr_2"])
        #expect(saved.currentIndex == 1)
        #expect(saved.position == 0)
    }

    /// Saving sends every id in order, the current index and the position in milliseconds.
    @Test func saveSendsIdsIndexAndMilliseconds() async throws {
        let server = StubServer { _ in
            StubResponse.data(
                Data(#"{"subsonic-response":{"status":"ok"}}"#.utf8),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        try await rest.savePlayQueueByIndex(ids: ["tr_1", "tr_2"], currentIndex: 1, position: 42.5)
        let request = try #require(server.requests.first)
        #expect(request.path.hasSuffix("/rest/savePlayQueueByIndex"))
        let ids = request.formValues.filter { $0.name == "id" }.map(\.value)
        #expect(ids == ["tr_1", "tr_2"])
        #expect(request.formValues.first { $0.name == "currentIndex" }?.value == "1")
        #expect(request.formValues.first { $0.name == "position" }?.value == "42500")
    }
}

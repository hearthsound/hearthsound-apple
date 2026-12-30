// SPDX-License-Identifier: MPL-2.0
// LyricsTests: getLyricsBySongId mapping with answers from the test server.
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
private func lyricsClient(_ body: String) -> (RestClient, StubServer, HTTPClient) {
    let server = StubServer { _ in
        StubResponse.data(
            Data(body.utf8),
            status: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
    let client = HTTPClient(log: HSLog { _, _ in })
    let rest = RestClient(
        connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
        http: client
    )
    return (rest, server, client)
}

/// The mapping of `getLyricsBySongId`.
@Suite("Lyrics REST")
struct LyricsRestTests {
    /// The real answer for "Tone flac": a 500 ms offset shifts every line earlier, clamped at zero.
    @Test func syncedLyricsFromTheTestServer() async throws {
        let body = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","type":"hearthsound","serverVersion":"0.7.2","openSubsonic":true,"lyricsList":{"structuredLyrics":[{"displayArtist":"Test Tones","displayTitle":"Tone flac","lang":"und","offset":500,"synced":true,"line":[{"start":0,"value":"Line one of the tone"},{"start":3000,"value":"Line two of the tone"},{"start":6000,"value":"Line three of the tone"},{"start":9000,"value":"Line four of the tone"},{"start":12000,"value":"Line five of the tone"},{"start":15000,"value":"Line six of the tone"},{"start":18000,"value":"Line seven of the tone"},{"start":21000,"value":"Line eight of the tone"},{"start":24000,"value":"Line nine of the tone"},{"start":27000,"value":"Line ten of the tone"}],"hearthsound":{"source":"01 Tone flac.lrc","sourceKind":"sidecar"}}]}}}
        """
        let (rest, server, client) = lyricsClient(body)
        defer {
            server.stop()
            client.invalidate()
        }
        let lyrics = try #require(try await rest.lyrics(id: "tr_1"))
        #expect(lyrics.isSynced)
        #expect(lyrics.lines.count == 10)
        #expect(lyrics.lines.map(\.id) == Array(0..<10))
        #expect(lyrics.lines[0].text == "Line one of the tone")
        #expect(lyrics.lines[0].start == 0)
        #expect(lyrics.lines[1].text == "Line two of the tone")
        #expect(lyrics.lines[1].start == 2.5)
        #expect(lyrics.lines[9].start == 26.5)
        #expect(lyrics.lines.allSatisfy { !$0.opensVerse })
    }

    /// The real answer for "Tone mp3": plain lines; the blank line opens the second verse.
    @Test func plainLyricsFromTheTestServer() async throws {
        let body = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","type":"hearthsound","serverVersion":"0.7.2","openSubsonic":true,"lyricsList":{"structuredLyrics":[{"displayArtist":"Test Tones","displayTitle":"Tone mp3","lang":"und","synced":false,"line":[{"value":"First verse, line one"},{"value":"First verse, line two"},{"value":""},{"value":"Second verse, line one"},{"value":"Second verse, line two"}],"hearthsound":{"source":"02 Tone mp3.lrc","sourceKind":"sidecar"}}]}}}
        """
        let (rest, server, client) = lyricsClient(body)
        defer {
            server.stop()
            client.invalidate()
        }
        let lyrics = try #require(try await rest.lyrics(id: "tr_2"))
        #expect(!lyrics.isSynced)
        #expect(lyrics.lines.map(\.text) == [
            "First verse, line one",
            "First verse, line two",
            "Second verse, line one",
            "Second verse, line two",
        ])
        #expect(lyrics.lines.map(\.opensVerse) == [false, false, true, false])
        #expect(lyrics.lines.allSatisfy { $0.start == nil })
        #expect(lyrics.lines.map(\.id) == [0, 1, 2, 3])
    }

    /// The first synced entry with lines wins; a missing start is zero; an entry without lines is skipped.
    @Test func syncedEntryWinsAndMissingStartIsZero() async throws {
        let body = """
        {"subsonic-response":{"status":"ok","lyricsList":{"structuredLyrics":[{"synced":false,"line":[{"value":"plain"}]},{"synced":true,"offset":1500,"line":[]},{"synced":true,"offset":1500,"line":[{"value":"no start"},{"start":4000,"value":"later"}]}]}}}
        """
        let (rest, server, client) = lyricsClient(body)
        defer {
            server.stop()
            client.invalidate()
        }
        let lyrics = try #require(try await rest.lyrics(id: "tr_1"))
        #expect(lyrics.isSynced)
        #expect(lyrics.lines.map(\.text) == ["no start", "later"])
        #expect(lyrics.lines[0].start == 0)
        #expect(lyrics.lines[1].start == 2.5)
    }

    /// A synced entry without lines falls back to the first entry with lines; none at all is nil.
    @Test func plainEntryWhenNoSyncedHasLines() async throws {
        let body = """
        {"subsonic-response":{"status":"ok","lyricsList":{"structuredLyrics":[{"synced":true,"line":[]},{"synced":false,"line":[{"value":"plain one"},{"value":""},{"value":"plain two"}]}]}}}
        """
        let (rest, server, client) = lyricsClient(body)
        defer {
            server.stop()
            client.invalidate()
        }
        let lyrics = try #require(try await rest.lyrics(id: "tr_1"))
        #expect(!lyrics.isSynced)
        #expect(lyrics.lines.map(\.text) == ["plain one", "plain two"])
        #expect(lyrics.lines.map(\.opensVerse) == [false, true])
    }

    /// Lines with surrounding spaces are trimmed, as LRC files often write them.
    @Test func linesAreTrimmed() async throws {
        let body = """
        {"subsonic-response":{"status":"ok","lyricsList":{"structuredLyrics":[{"synced":true,"line":[{"start":0,"value":" First synced line "},{"start":3000,"value":" Second synced line"}]},{"synced":false,"line":[{"value":" A plain line "},{"value":"  "},{"value":" Another plain line"}]}]}}}
        """
        let (rest, server, client) = lyricsClient(body)
        defer {
            server.stop()
            client.invalidate()
        }
        let lyrics = try #require(try await rest.lyrics(id: "tr_1"))
        #expect(lyrics.isSynced)
        #expect(lyrics.lines.map(\.text) == ["First synced line", "Second synced line"])

        let plainBody = """
        {"subsonic-response":{"status":"ok","lyricsList":{"structuredLyrics":[{"synced":false,"line":[{"value":" A plain line "},{"value":"  "},{"value":" Another plain line"}]}]}}}
        """
        let (rest2, server2, client2) = lyricsClient(plainBody)
        defer {
            server2.stop()
            client2.invalidate()
        }
        let plain = try #require(try await rest2.lyrics(id: "tr_1"))
        #expect(plain.lines.map(\.text) == ["A plain line", "Another plain line"])
        #expect(plain.lines.map(\.opensVerse) == [false, true])
    }

    /// An empty list and error 70 (unknown song) are no lyrics.
    @Test func emptyListAndUnknownSongAreNil() async throws {
        let empty = #"{"subsonic-response":{"status":"ok","lyricsList":{"structuredLyrics":[]}}}"#
        let (rest, server, client) = lyricsClient(empty)
        defer {
            server.stop()
            client.invalidate()
        }
        #expect(try await rest.lyrics(id: "tr_1") == nil)

        let unknown = #"{"subsonic-response":{"status":"failed","error":{"code":70,"message":"Song not found"}}}"#
        let (rest2, server2, client2) = lyricsClient(unknown)
        defer {
            server2.stop()
            client2.invalidate()
        }
        #expect(try await rest2.lyrics(id: "tr_missing") == nil)
    }
}

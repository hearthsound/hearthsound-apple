// SPDX-License-Identifier: MPL-2.0
// LyricsModelTests: reading lyrics, keeping answers and not keeping failures.
import Foundation
import HSModel
import HSRestAPI
import HSScreens
import HSTestSupport
import HSTransport
import Testing

/// A `getLyricsBySongId` answer with one synced line naming the song.
///
/// - Parameter id: The song's client id.
/// - Returns: The answer.
private func oneLineEnvelope(_ id: String) -> StubResponse {
    restEnvelope(
        """
        "lyricsList":{"structuredLyrics":[{"synced":true,"line":[{"start":0,"value":"Lyrics of \(id)"}]}]}
        """
    )
}

/// The model's states, caching and failures.
@MainActor
@Suite("Lyrics model")
struct LyricsModelTests {
    /// A failed read shows the failure, is not kept, and Try Again reads the song a second time.
    @Test func failureIsNotKeptAndRetryReadsAgain() async throws {
        let fail = Locked(true)
        let server = StubServer { request in
            guard request.path.hasSuffix("/rest/getLyricsBySongId") else {
                return restEnvelope("")
            }
            if fail.get() {
                return json(
                    #"{"subsonic-response":{"status":"failed","error":{"code":0,"message":"boom"}}}"#
                )
            }
            let id = request.formValues.first { $0.name == "id" }?.value ?? ""
            return oneLineEnvelope(id)
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let model = LyricsModel(rest: rest)
        let reads = {
            server.requests.filter { $0.path.hasSuffix("/rest/getLyricsBySongId") }.count
        }

        model.moved(current: "tr_1", ahead: nil)
        await poll {
            if case .failed = model.state { return true }
            return false
        }
        #expect(reads() == 1)

        fail.set(false)
        model.retry()
        await poll {
            if case .lyrics = model.state { return true }
            return false
        }
        #expect(reads() == 2)
        if case .lyrics(let lyrics) = model.state {
            #expect(lyrics.lines.first?.text == "Lyrics of tr_1")
        }

        // The answer is kept: moving away and back reads nothing new.
        model.moved(current: "tr_2", ahead: nil)
        await poll {
            if case .lyrics(let lyrics) = model.state {
                return lyrics.lines.first?.text == "Lyrics of tr_2"
            }
            return false
        }
        #expect(reads() == 3)
        model.moved(current: "tr_1", ahead: nil)
        if case .lyrics(let lyrics) = model.state {
            #expect(lyrics.lines.first?.text == "Lyrics of tr_1")
        } else {
            Issue.record("the kept answer was not shown")
        }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(reads() == 3)
    }

    /// No lyrics is a state of its own and is kept; a refused key opens Sign In.
    @Test func noLyricsAndUnauthorized() async throws {
        let server = StubServer { request in
            guard request.path.hasSuffix("/rest/getLyricsBySongId") else {
                return restEnvelope("")
            }
            let id = request.formValues.first { $0.name == "id" }?.value ?? ""
            if id == "tr_none" {
                return restEnvelope("\"lyricsList\":{\"structuredLyrics\":[]}")
            }
            return json(#"{"subsonic-response":{"status":"failed","error":{"code":40}}}"#)
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let model = LyricsModel(rest: rest)
        var unauthorized = 0
        model.onUnauthorized = { unauthorized += 1 }

        model.moved(current: "tr_none", ahead: nil)
        await poll {
            if case .none = model.state { return true }
            return false
        }

        model.moved(current: "tr_bad", ahead: nil)
        await poll {
            if case .failed = model.state { return true }
            return false
        }
        #expect(unauthorized == 1)
    }

    /// Moving to the song already read ahead shows its lyrics without another request.
    @Test func aheadSongIsReadOnce() async throws {
        let server = StubServer { request in
            guard request.path.hasSuffix("/rest/getLyricsBySongId") else {
                return restEnvelope("")
            }
            let id = request.formValues.first { $0.name == "id" }?.value ?? ""
            return oneLineEnvelope(id)
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let model = LyricsModel(rest: rest)
        let reads = { (id: String) in
            server.requests.filter {
                $0.path.hasSuffix("/rest/getLyricsBySongId")
                    && $0.formValues.first { $0.name == "id" }?.value == id
            }.count
        }

        model.moved(current: "tr_1", ahead: "tr_2")
        await poll {
            if case .lyrics = model.state { return true }
            return false
        }
        await poll { reads("tr_2") == 1 }
        try? await Task.sleep(for: .milliseconds(60))

        model.moved(current: "tr_2", ahead: nil)
        if case .lyrics(let lyrics) = model.state {
            #expect(lyrics.lines.first?.text == "Lyrics of tr_2")
        } else {
            Issue.record("the song read ahead was not shown at once")
        }
        #expect(reads("tr_2") == 1)
        #expect(reads("tr_1") == 1)
    }

    /// A song without lyrics is remembered, so going back to it asks nothing again.
    @Test func noLyricsIsRemembered() async throws {
        let server = StubServer { request in
            guard request.path.hasSuffix("/rest/getLyricsBySongId") else {
                return restEnvelope("")
            }
            let id = request.formValues.first { $0.name == "id" }?.value ?? ""
            if id == "tr_none" {
                return restEnvelope("\"lyricsList\":{\"structuredLyrics\":[]}")
            }
            return oneLineEnvelope(id)
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let model = LyricsModel(rest: rest)
        let reads = { (id: String) in
            server.requests.filter {
                $0.path.hasSuffix("/rest/getLyricsBySongId")
                    && $0.formValues.first { $0.name == "id" }?.value == id
            }.count
        }

        model.moved(current: "tr_none", ahead: nil)
        await poll {
            if case .none = model.state { return true }
            return false
        }
        #expect(reads("tr_none") == 1)

        model.moved(current: "tr_1", ahead: nil)
        await poll {
            if case .lyrics = model.state { return true }
            return false
        }
        model.moved(current: "tr_none", ahead: nil)
        if case .none = model.state {} else {
            Issue.record("the remembered no-lyrics answer was not shown")
        }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(reads("tr_none") == 1)
    }

    /// Forgetting a song rereads the current one while what is shown stays until the answer arrives.
    @Test func forgetReadsTheCurrentSongAgain() async throws {
        let changed = Locked(false)
        let server = StubServer { request in
            guard request.path.hasSuffix("/rest/getLyricsBySongId") else {
                return restEnvelope("")
            }
            let id = request.formValues.first { $0.name == "id" }?.value ?? ""
            let text = changed.get() ? "New lyrics of \(id)" : "Lyrics of \(id)"
            return restEnvelope(
                """
                "lyricsList":{"structuredLyrics":[{"synced":true,"line":[{"start":0,"value":"\(text)"}]}]}
                """
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let model = LyricsModel(rest: rest)
        model.moved(current: "tr_1", ahead: nil)
        await poll {
            if case .lyrics(let lyrics) = model.state {
                return lyrics.lines.first?.text == "Lyrics of tr_1"
            }
            return false
        }

        changed.set(true)
        model.forget(songID: "tr_1")
        // The old text stays while the new answer is read.
        if case .lyrics(let lyrics) = model.state {
            #expect(lyrics.lines.first?.text == "Lyrics of tr_1")
        } else {
            Issue.record("the shown lyrics were cleared before the new answer arrived")
        }
        await poll {
            if case .lyrics(let lyrics) = model.state {
                return lyrics.lines.first?.text == "New lyrics of tr_1"
            }
            return false
        }
    }

    /// Lyrics on screen stay when reading them again fails.
    @Test func shownLyricsStayWhenTheRereadFails() async throws {
        let fail = Locked(false)
        let server = StubServer { request in
            guard request.path.hasSuffix("/rest/getLyricsBySongId") else {
                return restEnvelope("")
            }
            if fail.get() {
                return json(#"{"subsonic-response":{"status":"failed","error":{"code":0,"message":"boom"}}}"#)
            }
            let id = request.formValues.first { $0.name == "id" }?.value ?? ""
            return oneLineEnvelope(id)
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let model = LyricsModel(rest: rest)
        model.moved(current: "tr_1", ahead: nil)
        await poll {
            if case .lyrics = model.state { return true }
            return false
        }

        fail.set(true)
        model.forget(songID: "tr_1")
        await poll {
            server.requests.filter { $0.path.hasSuffix("/rest/getLyricsBySongId") }.count >= 2
        }
        try? await Task.sleep(for: .milliseconds(80))
        if case .lyrics(let lyrics) = model.state {
            #expect(lyrics.lines.first?.text == "Lyrics of tr_1")
        } else {
            Issue.record("the shown lyrics were replaced by a failure")
        }
    }

    /// Forgetting a song while its first read is still running starts a fresh read and ignores the old answer.
    @Test func forgetIgnoresAnOlderReadInFlight() async throws {
        let changed = Locked(false)
        let server = StubServer { request in
            guard request.path.hasSuffix("/rest/getLyricsBySongId") else {
                return restEnvelope("")
            }
            let id = request.formValues.first { $0.name == "id" }?.value ?? ""
            let text = changed.get() ? "New lyrics of \(id)" : "Old lyrics of \(id)"
            let body = "{\"subsonic-response\":{\"status\":\"ok\",\"lyricsList\":{\"structuredLyrics\":[{\"synced\":true,\"line\":[{\"start\":0,\"value\":\"\(text)\"}]}]}}}"
            if changed.get() {
                return json(body)
            }
            return StubResponse(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: .chunks([.init(Data(body.utf8), delay: .milliseconds(250))])
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let model = LyricsModel(rest: rest)
        model.moved(current: "tr_1", ahead: nil)
        await poll {
            server.requests.contains { $0.path.hasSuffix("/rest/getLyricsBySongId") }
        }

        changed.set(true)
        model.forget(songID: "tr_1")
        await poll {
            if case .lyrics(let lyrics) = model.state {
                return lyrics.lines.first?.text == "New lyrics of tr_1"
            }
            return false
        }
        // The older, slower answer must not replace the new one.
        try? await Task.sleep(for: .milliseconds(400))
        if case .lyrics(let lyrics) = model.state {
            #expect(lyrics.lines.first?.text == "New lyrics of tr_1")
        } else {
            Issue.record("the new lyrics were lost")
        }
    }
    /// A failed read shows the answer stored for a download.
    @Test func failedReadShowsStoredAnswer() async throws {
        let server = StubServer { _ in
            json(#"{"subsonic-response":{"status":"failed","error":{"code":0,"message":"boom"}}}"#)
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let model = LyricsModel(rest: rest)
        model.stored = { _ in
            StoredLyrics(lyrics: Lyrics(
                isSynced: false,
                lines: [LyricsLine(id: 0, text: "saved line", start: nil, opensVerse: false)]
            ))
        }
        model.moved(current: "tr_1", ahead: nil)
        await poll {
            if case .lyrics(let lyrics) = model.state {
                return lyrics.lines.first?.text == "saved line"
            }
            return false
        }
        if case .lyrics(let lyrics) = model.state {
            #expect(lyrics.lines.first?.text == "saved line")
        } else {
            Issue.record("expected the stored lyrics")
        }
    }

}

// SPDX-License-Identifier: MPL-2.0
// LyricsPreviews: the lyrics panel synced, plain, loading, empty and failed.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// One `subsonic-response` answer with the given members.
///
/// - Parameter body: The members inside `subsonic-response`.
/// - Returns: The stub answer.
private func lyricsEnvelope(_ body: String) -> StubResponse {
    StubResponse.data(
        Data("{\"subsonic-response\":{\"status\":\"ok\",\(body)}}".utf8),
        status: 200,
        headers: ["Content-Type": "application/json"]
    )
}

/// A `getSong` answer with a stored flac file.
///
/// - Parameter id: The song's client id.
/// - Returns: The stub answer.
private func lyricsSongAnswer(_ id: String) -> StubResponse {
    lyricsEnvelope(
        """
        "song":{"id":"\(id)","title":"Sample Song","artist":"Sample Artist","duration":180,\
        "contentType":"audio/flac","suffix":"flac","size":123456,"channelCount":2,\
        "hearthsound":{"availability":"local","inLibrary":true,"disliked":false,\
        "quality":{"format":"flac","bitrateKbps":850,"sampleRate":44100,"bitDepth":16,"lossless":true}}}
        """
    )
}

/// A synced lyrics answer: ten lines, one every three seconds.
private let syncedLyricsAnswer = """
"lyricsList":{"structuredLyrics":[{"synced":true,"line":[\
{"start":0,"value":"The morning opens on a quiet street"},\
{"start":3000,"value":"A kettle sings and the curtains lift"},\
{"start":6000,"value":"Somebody calls from the bottom of the stairs"},\
{"start":9000,"value":"And the day begins with a borrowed song"},\
{"start":12000,"value":"We carry the light like water in our hands"},\
{"start":15000,"value":"We carry the light like water in our hands"},\
{"start":18000,"value":"The evening settles on a slower road"},\
{"start":21000,"value":"A window glows and the kettle sings"},\
{"start":24000,"value":"Somebody calls from the bottom of the stairs"},\
{"start":27000,"value":"And the day ends with a borrowed song"}]}]}
"""

/// A plain lyrics answer: two verses separated by a blank line.
private let plainLyricsAnswer = """
"lyricsList":{"structuredLyrics":[{"synced":false,"line":[\
{"value":"The first verse is a long way from here"},\
{"value":"The second line keeps close behind"},\
{"value":""},\
{"value":"The second verse is a short walk away"},\
{"value":"And the last line finds the door"}]}]}
"""

/// The stub server of the lyrics previews: the song lookup, the stream, and one lyrics answer.
///
/// - Parameter lyrics: The answer for `getLyricsBySongId`, when the preview reads any.
/// - Returns: The server behavior.
private func lyricsServer(_ lyrics: String?) -> PreviewServer {
    .answering { request in
        if request.path.hasSuffix("/rest/getSong") {
            let id = request.formValues.first { $0.name == "id" }?.value ?? "tr_1"
            return lyricsSongAnswer(id)
        }
        if request.path.hasSuffix("/rest/getLyricsBySongId") {
            if let lyrics {
                return lyricsEnvelope(lyrics)
            }
            return lyricsEnvelope(#""lyricsList":{"structuredLyrics":[]}"#)
        }
        if request.path.hasSuffix("/rest/stream") {
            return StubResponse.data(
                Data(repeating: 1, count: 4096),
                status: 200,
                headers: ["Content-Type": "audio/flac"]
            )
        }
        return lyricsEnvelope("")
    }
}

/// Waits until the condition holds, for up to a second.
///
/// - Parameter condition: The condition to poll.
@MainActor
private func lyricsWait(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<100 {
        if condition() {
            return
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// Queues a song, reports it playing ten seconds in and asks for its lyrics.
///
/// - Parameters:
///   - session: The preview session.
///   - engine: The fake engine.
@MainActor
private func lyricsStart(_ session: SessionModel, _ engine: FakeEngine) async {
    let song = Song(
        id: "tr_1",
        title: "Sample Song",
        artists: [ArtistCredit(id: "ar_1", name: "Sample Artist")],
        duration: 180,
        availability: .local,
        inLibrary: true
    )
    session.lyrics.moved(current: "tr_1", ahead: nil)
    session.playback.play([song], startingAt: 0)
    await lyricsWait { engine.loadRecords.count == 1 }
    guard let token = engine.loadRecords.first?.item.token else { return }
    engine.emit(.playing, token: token)
    engine.emit(.duration(180), token: token)
    engine.emit(.position(10, received: nil), token: token)
    await lyricsWait { session.playback.phase == .playing }
    await lyricsWait {
        if case .lyrics = session.lyrics.state { return true }
        return false
    }
}

#Preview("Synced") {
    PreviewSession(
        server: lyricsServer(syncedLyricsAnswer),
        prepare: { session, engine in
            await lyricsStart(session, engine)
        }
    ) { session in
        LyricsView(session: session)
            .padding(.horizontal, 24)
    }
}

#Preview("Plain") {
    PreviewSession(
        server: lyricsServer(plainLyricsAnswer),
        prepare: { session, engine in
            await lyricsStart(session, engine)
        }
    ) { session in
        LyricsView(session: session)
            .padding(.horizontal, 24)
    }
}

#Preview("Loading") {
    PreviewSession(
        server: .silent,
        prepare: { session, _ in
            session.lyrics.moved(current: "tr_1", ahead: nil)
        }
    ) { session in
        LyricsView(session: session)
            .padding(.horizontal, 24)
    }
}

#Preview("No Lyrics") {
    PreviewSession(
        server: lyricsServer(nil),
        prepare: { session, engine in
            await lyricsStart(session, engine)
        }
    ) { session in
        LyricsView(session: session)
            .padding(.horizontal, 24)
    }
}

#Preview("Failed") {
    PreviewSession(
        server: .answering { request in
            if request.path.hasSuffix("/rest/getLyricsBySongId") {
                return StubResponse.data(
                    Data(#"{"subsonic-response":{"status":"failed","error":{"code":0,"message":"boom"}}}"#.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return lyricsEnvelope("")
        },
        prepare: { session, _ in
            session.lyrics.moved(current: "tr_1", ahead: nil)
            await lyricsWait {
                if case .failed = session.lyrics.state { return true }
                return false
            }
        }
    ) { session in
        LyricsView(session: session)
            .padding(.horizontal, 24)
    }
}

#Preview("Dark") {
    PreviewSession(
        server: lyricsServer(syncedLyricsAnswer),
        prepare: { session, engine in
            await lyricsStart(session, engine)
        }
    ) { session in
        LyricsView(session: session)
            .padding(.horizontal, 24)
    }
    .environment(\.colorScheme, .dark)
}

#Preview("Large Text") {
    PreviewSession(
        server: lyricsServer(syncedLyricsAnswer),
        prepare: { session, engine in
            await lyricsStart(session, engine)
        }
    ) { session in
        LyricsView(session: session)
            .padding(.horizontal, 24)
    }
    .dynamicTypeSize(.accessibility5)
}

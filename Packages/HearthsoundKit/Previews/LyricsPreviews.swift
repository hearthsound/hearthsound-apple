// SPDX-License-Identifier: MPL-2.0
// LyricsPreviews: the lyrics panel synced, plain, loading, empty and failed.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// The states of the lyrics panel.
enum LyricsScene: String, PreviewScene {
    /// Synced lyrics that follow the song.
    case synced = "Synced"
    /// Plain lyrics, not synced to the music.
    case plain = "Plain"
    /// The lyrics are still loading.
    case loading = "Loading"
    /// The song has no lyrics.
    case none = "None"
    /// Loading the lyrics failed.
    case failed = "Failed"

    /// How the server behaves.
    var server: PreviewServer {
        switch self {
        case .plain:
            return lyricsServer(SampleServer.plainLyricsAnswer)
        case .none:
            return lyricsServer(SampleServer.noLyricsAnswer)
        case .failed:
            return .answering { request in
                if request.path.hasSuffix("/rest/getLyricsBySongId") {
                    return SampleServer.failure("boom")
                }
                return SampleServer.answer(request)
            }
        case .synced:
            return lyricsServer(SampleServer.syncedLyricsAnswer)
        case .loading:
            return .silent
        }
    }

    /// Starts playback and asks for the lyrics once the session exists.
    var prepare: @MainActor (SessionModel, FakeEngine) async -> Void {
        switch self {
        case .synced, .plain, .none, .failed:
            return { session, engine in
                let song = Samples.song(1)
                session.lyrics.moved(current: song.id, ahead: nil)
                await SamplePlayback.startPlaying(session, engine, songs: [song], at: 10)
                await SamplePlayback.waitUntil {
                    switch session.lyrics.state {
                    case .lyrics, .none, .failed:
                        return true
                    case .loading:
                        return false
                    }
                }
            }
        case .loading:
            return { session, _ in
                session.lyrics.moved(current: "tr_1", ahead: nil)
            }
        }
    }
}

/// A sample server whose lyrics answer is the given one, and everything else the default sample server.
///
/// - Parameter lyrics: The answer for `getLyricsBySongId`, inside the envelope.
/// - Returns: The server behavior.
private func lyricsServer(_ lyrics: String) -> PreviewServer {
    .answering { request in
        if request.path.hasSuffix("/rest/getLyricsBySongId") {
            return SampleServer.envelope(lyrics)
        }
        return SampleServer.answer(request)
    }
}

#Preview("Lyrics", arguments: LyricsScene.allCases) { scene in
    PreviewSession(server: scene.server, prepare: scene.prepare) { session in
        LyricsView(session: session)
            .padding(.horizontal, 24)
    }
}

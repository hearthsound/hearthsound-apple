// SPDX-License-Identifier: MPL-2.0
// PlayerPreviews: the full player playing, paused, fetching, failed, long titles, no artwork, dark, large text and landscape.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// A sample song for the player previews.
///
/// - Parameters:
///   - title: The song title.
///   - artist: The artist name.
///   - duration: The song length in seconds.
///   - availability: Whether the server holds the song.
///   - hasImage: Whether the album has a cover.
/// - Returns: The song.
private func playerSong(
    title: String = "Sample Song",
    artist: String = "Sample Artist",
    duration: TimeInterval = 214,
    availability: Availability = .local,
    hasImage: Bool = true
) -> Song {
    Song(
        id: "tr_1",
        title: title,
        artists: [ArtistCredit(id: "ar_1", name: artist)],
        albumID: "al_1",
        albumTitle: "Sample Album 1",
        duration: duration,
        availability: availability,
        inLibrary: true,
        hasImage: hasImage
    )
}

/// One `subsonic-response` answer with the given members.
///
/// - Parameter body: The members inside `subsonic-response`.
/// - Returns: The stub answer.
private func playerEnvelope(_ body: String) -> StubResponse {
    StubResponse.data(
        Data("{\"subsonic-response\":{\"status\":\"ok\",\(body)}}".utf8),
        status: 200,
        headers: ["Content-Type": "application/json"]
    )
}

/// A `getSong` answer for one song, with a stored flac file or without one.
///
/// - Parameters:
///   - song: The song described.
///   - stored: Whether the server holds the file.
/// - Returns: The stub answer.
private func playerSongAnswer(_ song: Song, stored: Bool) -> StubResponse {
    let artists = song.artists
        .map { "{\"id\":\"\($0.id)\",\"name\":\"\($0.name)\"}" }
        .joined(separator: ",")
    let albumID = song.albumID ?? ""
    let album = song.albumTitle ?? ""
    let duration = Int(song.duration ?? 0)
    let file: String
    if stored {
        file = """
        "contentType":"audio/flac","suffix":"flac","size":123456,"channelCount":2,\
        "hearthsound":{"availability":"local","inLibrary":true,"disliked":false,\
        "quality":{"format":"flac","bitrateKbps":850,"sampleRate":44100,"bitDepth":16,"lossless":true}}
        """
    } else {
        file = """
        "contentType":"","suffix":"","size":0,\
        "hearthsound":{"availability":"remote","inLibrary":true,"disliked":false}
        """
    }
    return playerEnvelope(
        """
        "song":{"id":"\(song.id)","title":"\(song.title)","album":"\(album)","albumId":"\(albumID)",\
        "artists":[\(artists)],"duration":\(duration),\(file)}
        """
    )
}

/// The stub server of the player previews: the song lookup, the acquisition answer and empty answers for the rest.
///
/// - Parameters:
///   - song: The song whose lookup the server answers.
///   - stored: Whether the lookup reports a stored file.
///   - acquire: The acquisition row for `hsAcquire`, when the preview asks for one.
/// - Returns: The server behavior.
private func playerServer(song: Song, stored: Bool, acquire: String? = nil) -> PreviewServer {
    .answering { request in
        if request.path.hasSuffix("/rest/getSong") {
            return playerSongAnswer(song, stored: stored)
        }
        if request.path.hasSuffix("/rest/hsAcquire"), let acquire {
            return playerEnvelope("\"acquisitions\":{\"acquisition\":[\(acquire)]}")
        }
        return playerEnvelope("")
    }
}

/// Waits until the condition holds, for up to a second.
///
/// - Parameter condition: The condition to poll.
@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<100 {
        if condition() {
            return
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// Queues one song, waits for the engine to load it and reports it playing at a position.
///
/// - Parameters:
///   - session: The preview session.
///   - engine: The fake engine.
///   - song: The song to queue.
///   - position: Where the song plays.
@MainActor
private func startPlaying(
    _ session: SessionModel,
    _ engine: FakeEngine,
    song: Song,
    at position: TimeInterval
) async {
    session.playback.play([song], startingAt: 0)
    await waitUntil { engine.loadRecords.count == 1 }
    guard let token = engine.loadRecords.first?.item.token else { return }
    engine.emit(.playing, token: token)
    engine.emit(.duration(song.duration ?? 0), token: token)
    engine.emit(.position(position, received: nil), token: token)
    await waitUntil { session.playback.phase == .playing }
}

#Preview("Playing") {
    let song = playerSong()
    PreviewSession(
        server: playerServer(song: song, stored: true),
        prepare: { session, engine in
            await startPlaying(session, engine, song: song, at: 62)
        }
    ) { session in
        PlayerView(session: session)
    }
}

#Preview("Paused") {
    let song = playerSong()
    PreviewSession(
        server: playerServer(song: song, stored: true),
        prepare: { session, engine in
            await startPlaying(session, engine, song: song, at: 62)
            session.playback.pause()
            await waitUntil { session.playback.phase == .paused }
        }
    ) { session in
        PlayerView(session: session)
    }
}

#Preview("Fetching") {
    let song = playerSong(availability: .remote)
    PreviewSession(
        server: playerServer(
            song: song,
            stored: false,
            acquire: "{\"id\":\"ac_1\",\"targetId\":\"tr_1\",\"state\":\"downloading\",\"percent\":42}"
        ),
        prepare: { session, _ in
            session.playback.play([song], startingAt: 0)
            await waitUntil {
                if case .waiting = session.playback.phase { return true }
                return false
            }
        }
    ) { session in
        PlayerView(session: session)
    }
}

#Preview("Failed") {
    let song = playerSong(availability: .remote)
    PreviewSession(
        server: playerServer(
            song: song,
            stored: false,
            acquire: """
            {"id":"ac_1","targetId":"tr_1","state":"failed",\
            "failureReason":"no-candidates","failureDetail":"Nothing found"}
            """
        ),
        prepare: { session, _ in
            session.playback.play([song], startingAt: 0)
            await waitUntil {
                if case .failed = session.playback.phase { return true }
                return false
            }
        }
    ) { session in
        PlayerView(session: session)
    }
}

#Preview("Long Titles") {
    let song = playerSong(
        title: "A Very Long Song Title That Keeps Going and Going Across the Whole Player",
        artist: "An Artist With a Very Long Name Indeed, Another Artist, and One More"
    )
    PreviewSession(
        server: playerServer(song: song, stored: true),
        prepare: { session, engine in
            await startPlaying(session, engine, song: song, at: 62)
        }
    ) { session in
        PlayerView(session: session)
    }
}

#Preview("No Artwork") {
    let song = playerSong(hasImage: false)
    PreviewSession(
        server: playerServer(song: song, stored: true),
        prepare: { session, engine in
            await startPlaying(session, engine, song: song, at: 62)
        }
    ) { session in
        PlayerView(session: session)
    }
}

#Preview("Dark") {
    let song = playerSong()
    PreviewSession(
        server: playerServer(song: song, stored: true),
        prepare: { session, engine in
            await startPlaying(session, engine, song: song, at: 62)
        }
    ) { session in
        PlayerView(session: session)
    }
    .environment(\.colorScheme, .dark)
}

#Preview("Large Text") {
    let song = playerSong()
    PreviewSession(
        server: playerServer(song: song, stored: true),
        prepare: { session, engine in
            await startPlaying(session, engine, song: song, at: 62)
        }
    ) { session in
        PlayerView(session: session)
    }
    .dynamicTypeSize(.accessibility5)
}

#Preview("Landscape") {
    let song = playerSong()
    PreviewSession(
        server: playerServer(song: song, stored: true),
        prepare: { session, engine in
            await startPlaying(session, engine, song: song, at: 62)
        }
    ) { session in
        PlayerView(session: session)
    }
    .environment(\.verticalSizeClass, .compact)
    .frame(width: 852, height: 393)
}

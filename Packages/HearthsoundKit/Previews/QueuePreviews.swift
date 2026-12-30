// SPDX-License-Identifier: MPL-2.0
// QueuePreviews: the queue with a long list, with nothing upcoming, and with songs the server is fetching.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// A song for the queue previews.
///
/// - Parameters:
///   - number: The song's number, used for its id and title.
///   - availability: Whether the server holds the song.
/// - Returns: The song.
private func queuePreviewSong(_ number: Int, availability: Availability = .local) -> Song {
    Song(
        id: "tr_\(number)",
        title: "Sample Song \(number)",
        artists: [ArtistCredit(id: "ar_1", name: "Sample Artist")],
        albumID: "al_1",
        albumTitle: "Sample Album 1",
        duration: 180 + TimeInterval(number * 7),
        availability: availability,
        inLibrary: true
    )
}

/// One `subsonic-response` answer with the given members.
///
/// - Parameter body: The members inside `subsonic-response`.
/// - Returns: The stub answer.
private func queueEnvelope(_ body: String) -> StubResponse {
    StubResponse.data(
        Data("{\"subsonic-response\":{\"status\":\"ok\",\(body)}}".utf8),
        status: 200,
        headers: ["Content-Type": "application/json"]
    )
}

/// A `getSong` answer with a stored flac file for one song.
///
/// - Parameter song: The song described.
/// - Returns: The stub answer.
private func queueStoredAnswer(_ song: Song) -> StubResponse {
    queueEnvelope(
        """
        "song":{"id":"\(song.id)","title":"\(song.title)","album":"Sample Album 1","albumId":"al_1",\
        "artists":[{"id":"ar_1","name":"Sample Artist"}],"duration":\(Int(song.duration ?? 0)),\
        "contentType":"audio/flac","suffix":"flac","size":123456,"channelCount":2,\
        "hearthsound":{"availability":"local","inLibrary":true,"disliked":false,\
        "quality":{"format":"flac","bitrateKbps":850,"sampleRate":44100,"bitDepth":16,"lossless":true}}}
        """
    )
}

/// The stub server of the queue previews: a stored flac for every song and stream bytes.
private let queueServer = PreviewServer.answering { request in
    if request.path.hasSuffix("/rest/getSong") {
        let id = request.formValues.first { $0.name == "id" }?.value ?? "tr_1"
        return queueStoredAnswer(Song(id: id, title: "Sample Song", duration: 180))
    }
    if request.path.hasSuffix("/rest/stream") {
        return StubResponse.data(
            Data(repeating: 1, count: 4096),
            status: 200,
            headers: ["Content-Type": "audio/flac"]
        )
    }
    return queueEnvelope("")
}

/// Waits until the condition holds, for up to a second.
///
/// - Parameter condition: The condition to poll.
@MainActor
private func queueWait(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<100 {
        if condition() {
            return
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// Plays a queue at a song and reports it playing partway in.
///
/// - Parameters:
///   - session: The preview session.
///   - engine: The fake engine.
///   - songs: The queue.
///   - start: The index to start at.
@MainActor
private func queueStartPlaying(
    _ session: SessionModel,
    _ engine: FakeEngine,
    songs: [Song],
    start: Int
) async {
    session.playback.play(songs, startingAt: start)
    await queueWait { engine.loadRecords.count == 1 }
    guard let token = engine.loadRecords.first?.item.token else { return }
    engine.emit(.playing, token: token)
    engine.emit(.duration(songs[start].duration ?? 0), token: token)
    engine.emit(.position(55, received: nil), token: token)
    await queueWait { session.playback.phase == .playing }
}

#Preview("Long Queue") {
    let songs = (1...12).map { queuePreviewSong($0) }
    PreviewSession(
        server: queueServer,
        prepare: { session, engine in
            await queueStartPlaying(session, engine, songs: songs, start: 6)
        }
    ) { session in
        QueueList(session: session)
    }
}

#Preview("Nothing Upcoming") {
    let songs = [queuePreviewSong(1), queuePreviewSong(2)]
    PreviewSession(
        server: queueServer,
        prepare: { session, engine in
            await queueStartPlaying(session, engine, songs: songs, start: 1)
        }
    ) { session in
        QueueList(session: session)
    }
}

#Preview("Fetching Songs") {
    let songs = [
        queuePreviewSong(1),
        queuePreviewSong(2, availability: .remote),
        queuePreviewSong(3, availability: .acquiring),
        queuePreviewSong(4, availability: .remote),
        queuePreviewSong(5, availability: .unavailable),
        queuePreviewSong(6),
    ]
    PreviewSession(
        server: queueServer,
        prepare: { session, engine in
            await queueStartPlaying(session, engine, songs: songs, start: 0)
        }
    ) { session in
        QueueList(session: session)
    }
}

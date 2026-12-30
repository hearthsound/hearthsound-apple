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
        albumID: "al_\(number)",
        albumTitle: "Sample Album \(number)",
        duration: 180 + TimeInterval(number * 7),
        availability: availability,
        inLibrary: true,
        hasImage: true
    )
}

/// The states of the queue.
enum QueueScene: String, PreviewScene {
    /// Twelve songs, with the seventh playing.
    case long = "Long"
    /// The last song of two playing, with nothing after it.
    case nothingUpcoming = "Nothing Upcoming"
    /// Songs the server has yet to fetch, is fetching, failed to fetch or cannot play.
    case fetching = "Fetching"

    /// The queue songs.
    var songs: [Song] {
        switch self {
        case .long:
            return (1...12).map { queuePreviewSong($0) }
        case .nothingUpcoming:
            return [queuePreviewSong(1), queuePreviewSong(2)]
        case .fetching:
            return [
                queuePreviewSong(1),
                queuePreviewSong(2, availability: .remote),
                queuePreviewSong(3, availability: .acquiring),
                queuePreviewSong(4, availability: .remote),
                queuePreviewSong(5, availability: .unavailable),
                queuePreviewSong(6),
            ]
        }
    }

    /// The index the queue starts at.
    var start: Int {
        switch self {
        case .long:
            return 6
        case .nothingUpcoming:
            return 1
        case .fetching:
            return 0
        }
    }

    /// Starts playback once the session exists.
    var prepare: @MainActor (SessionModel, FakeEngine) async -> Void {
        let songs = self.songs
        let start = self.start
        return { session, engine in
            await SamplePlayback.startPlaying(session, engine, songs: songs, startingAt: start, at: 55)
        }
    }
}

#Preview("Queue", arguments: QueueScene.allCases) { scene in
    PreviewSession(server: .sample, prepare: scene.prepare) { session in
        QueueList(session: session)
    }
}

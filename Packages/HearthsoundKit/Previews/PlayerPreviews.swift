// SPDX-License-Identifier: MPL-2.0
// PlayerPreviews: the full player playing, paused, fetching, failed, liked, with long titles and without artwork.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// A song for the player previews.
///
/// - Parameters:
///   - title: The song title.
///   - artist: The artist name.
///   - duration: The song length in seconds.
///   - availability: Whether the server holds the song.
///   - hasImage: Whether the album has a cover.
///   - feedback: The listener's opinion of the song.
/// - Returns: The song.
private func playerSong(
    title: String = "Sample Song",
    artist: String = "Sample Artist",
    duration: TimeInterval = 214,
    availability: Availability = .local,
    hasImage: Bool = true,
    feedback: Feedback = Feedback()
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
        hasImage: hasImage,
        feedback: feedback
    )
}

/// The states of the full player.
enum PlayerScene: String, PreviewScene {
    /// A stored song playing partway in.
    case playing = "Playing"
    /// A stored song paused partway in.
    case paused = "Paused"
    /// A remote song whose fetch is downloading at 42 percent.
    case fetching = "Fetching"
    /// A remote song whose fetch failed.
    case failed = "Failed"
    /// A stored song the listener liked.
    case liked = "Liked"
    /// A song with a very long title and artist line.
    case longTitles = "Long Titles"
    /// A stored song whose album has no cover.
    case noArtwork = "No Artwork"
    /// A song of a station playing, with the station line above the title.
    case station = "Station"
    /// A station waiting for more songs after its last loaded song.
    case findingSongs = "Finding Songs"

    /// The song shown.
    var song: Song {
        switch self {
        case .fetching, .failed:
            return SampleServer.remoteSong
        case .liked:
            return playerSong(feedback: Feedback(isLiked: true))
        case .longTitles:
            return playerSong(
                title: "A Very Long Song Title That Keeps Going and Going Across the Whole Player",
                artist: "An Artist With a Very Long Name Indeed, Another Artist, and One More"
            )
        case .noArtwork:
            return playerSong(hasImage: false)
        case .playing, .paused, .station, .findingSongs:
            return playerSong()
        }
    }

    /// How the server behaves.
    var server: PreviewServer {
        switch self {
        case .fetching:
            return .answering(SampleServer.remoteAnswer(SampleServer.downloadingAcquisition))
        case .failed:
            return .answering(SampleServer.remoteAnswer(SampleServer.failedAcquisition))
        case .findingSongs:
            return .answering { request in
                if request.path.hasPrefix("/api/v1/radio/"), request.path.hasSuffix("/tracks") {
                    DispatchSemaphore(value: 0).wait()
                }
                return SampleServer.answer(request)
            }
        default:
            return .sample
        }
    }

    /// Starts playback and waits for the state the scene shows.
    var prepare: @MainActor (SessionModel, FakeEngine) async -> Void {
        switch self {
        case .playing, .liked, .longTitles, .noArtwork:
            return { session, engine in
                await SamplePlayback.startPlaying(session, engine, songs: [self.song], at: 62)
            }
        case .paused:
            return { session, engine in
                await SamplePlayback.startPlaying(session, engine, songs: [self.song], at: 62)
                session.playback.pause()
                await SamplePlayback.waitUntil { session.playback.phase == .paused }
            }
        case .fetching:
            return { session, _ in
                session.playback.play([SampleServer.remoteSong], startingAt: 0)
                await SamplePlayback.waitUntil {
                    if case .waiting = session.playback.phase { return true }
                    return false
                }
            }
        case .failed:
            return { session, _ in
                session.playback.play([SampleServer.remoteSong], startingAt: 0)
                await SamplePlayback.waitUntil {
                    if case .failed = session.playback.phase { return true }
                    return false
                }
            }
        case .station:
            return { session, engine in
                await SamplePlayback.startStation(session, engine)
            }
        case .findingSongs:
            return { session, engine in
                await SamplePlayback.startStation(session, engine, jumpToLast: true)
            }
        }
    }
}

#Preview("Player", arguments: PlayerScene.allCases) { scene in
    PreviewSession(chrome: .none, server: scene.server, prepare: scene.prepare) { session in
        PlayerView(session: session)
    }
}

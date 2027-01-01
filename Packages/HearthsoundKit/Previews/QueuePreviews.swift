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
    /// A station playing, with its songs hidden until they play.
    case stationPlaying = "Station Playing"
    /// A station whose last request for songs failed.
    case stationFailed = "Station Failed"
    /// A station that ran out of songs.
    case ranOut = "Ran Out"
    /// A queue at its last song with Autoplay on and its station request still out.
    case autoplayReady = "Autoplay Ready"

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
        case .stationPlaying, .stationFailed, .ranOut, .autoplayReady:
            return []
        }
    }

    /// How the server behaves for a station scene.
    var server: PreviewServer {
        switch self {
        case .stationFailed:
            return .answering { request in
                if request.path.hasPrefix("/api/v1/radio/"), request.path.hasSuffix("/tracks") {
                    return SampleServer.json(
                        "{\"type\":\"https://hearthsound.app/problems/radio-unavailable\",\"title\":\"Unavailable\",\"status\":503,\"code\":\"radio-unavailable\"}",
                        status: 503
                    )
                }
                return SampleServer.answer(request)
            }
        case .ranOut:
            return .answering { request in
                if request.path.hasSuffix("/api/v1/radio") {
                    return SampleServer.radioStart(numbers: [1])
                }
                if request.path.hasPrefix("/api/v1/radio/"), request.path.hasSuffix("/tracks") {
                    return SampleServer.radioBatchItems([])
                }
                return SampleServer.answer(request)
            }
        case .autoplayReady:
            return .answering { request in
                if request.path.hasSuffix("/api/v1/radio") {
                    DispatchSemaphore(value: 0).wait()
                }
                return SampleServer.answer(request)
            }
        default:
            return .sample
        }
    }

    /// The index the queue starts at.
    var start: Int {
        switch self {
        case .long:
            return 6
        case .nothingUpcoming:
            return 1
        case .fetching, .stationPlaying, .stationFailed, .ranOut, .autoplayReady:
            return 0
        }
    }

    /// Starts playback once the session exists.
    var prepare: @MainActor (SessionModel, FakeEngine) async -> Void {
        let songs = self.songs
        let start = self.start
        switch self {
        case .stationPlaying, .stationFailed, .ranOut:
            return { session, engine in
                await SamplePlayback.startStation(session, engine, at: 55)
            }
        case .autoplayReady:
            return { session, engine in
                await SamplePlayback.startPlaying(
                    session,
                    engine,
                    songs: [queuePreviewSong(1), queuePreviewSong(2)],
                    startingAt: 1,
                    at: 55
                )
                session.playback.setAutoplay(true)
            }
        default:
            return { session, engine in
                await SamplePlayback.startPlaying(session, engine, songs: songs, startingAt: start, at: 55)
            }
        }
    }
}

/// The queue over the player background, as the player shows it.
private struct QueuePreviewView<Content: View>: View {
    /// The signed-in session.
    let session: SessionModel
    /// The queue, given the measured frame of the player background.
    let content: (CGRect) -> Content

    @State private var backgroundFrame = CGRect.zero

    /// The player background with the queue on top of it.
    var body: some View {
        ZStack {
            if let song = session.playback.currentQueueSong {
                PlayerBackground(session: session, song: song) { frame in
                    backgroundFrame = frame
                }
            }
            content(backgroundFrame)
                .padding(.horizontal, 24)
        }
    }
}

#Preview("Queue", arguments: QueueScene.allCases) { scene in
    PreviewSession(chrome: .none, server: scene.server, prepare: scene.prepare) { session in
        QueuePreviewView(session: session) { backgroundFrame in
            QueueList(session: session, backgroundFrame: backgroundFrame)
        }
    }
}

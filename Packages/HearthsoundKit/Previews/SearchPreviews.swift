// SPDX-License-Identifier: MPL-2.0
// SearchPreviews: the search tab in each state, and one search kind's full list in each state.
import Foundation
import HSModel
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// The search answers of the previews, in the server's JSON shape.
private enum SearchSample {
    /// One track summary.
    ///
    /// - Parameters:
    ///   - song: The song.
    ///   - score: The search score.
    /// - Returns: The JSON object.
    static func track(_ song: Song, score: Double) -> String {
        let artists = song.artists
            .map { "{\"id\":\"\($0.id)\",\"name\":\"\($0.name)\"}" }
            .joined(separator: ",")
        let albumID = song.albumID.map { "\"\($0)\"" } ?? "null"
        let albumTitle = song.albumTitle.map { "\"\($0)\"" } ?? "null"
        let duration = song.duration.map { "\(Int($0 * 1000))" } ?? "null"
        return """
        {"id":"\(song.id)","title":"\(song.title)","artists":[\(artists)],"albumId":\(albumID),\
        "albumTitle":\(albumTitle),"availability":"\(song.availability.rawValue)",\
        "inLibrary":\(song.inLibrary),"liked":\(song.feedback.isLiked),"disliked":\(song.feedback.isDisliked),\
        "hasImage":\(song.hasImage),"score":\(score),"durationMs":\(duration)}
        """
    }

    /// One album summary.
    ///
    /// - Parameters:
    ///   - album: The album.
    ///   - score: The search score.
    /// - Returns: The JSON object.
    static func album(_ album: Album, score: Double) -> String {
        let year = album.year.map(String.init) ?? "null"
        return """
        {"id":"\(album.id)","title":"\(album.title)","hasImage":true,"inLibrary":\(album.inLibrary),\
        "score":\(score),"displayArtist":"\(album.artistLine)","year":\(year)}
        """
    }

    /// One artist summary.
    ///
    /// - Parameters:
    ///   - artist: The artist.
    ///   - score: The search score.
    /// - Returns: The JSON object.
    static func artist(_ artist: Artist, score: Double) -> String {
        """
        {"id":"\(artist.id)","name":"\(artist.name)","hasImage":true,"inLibrary":\(artist.inLibrary),"score":\(score)}
        """
    }

    /// A search answer with the given members.
    ///
    /// - Parameters:
    ///   - tracks: The track summaries.
    ///   - albums: The album summaries.
    ///   - artists: The artist summaries.
    ///   - incomplete: Whether the catalog sources did not answer in time.
    /// - Returns: The JSON body.
    static func page(
        tracks: [String] = [],
        albums: [String] = [],
        artists: [String] = [],
        incomplete: Bool = false
    ) -> String {
        """
        {"tracks":[\(tracks.joined(separator: ","))],"albums":[\(albums.joined(separator: ","))],\
        "artists":[\(artists.joined(separator: ","))],"incomplete":\(incomplete),"nextCursor":null}
        """
    }

    /// A search answer with songs, albums and artists.
    ///
    /// - Parameter incomplete: Whether the catalog sources did not answer in time.
    /// - Returns: The JSON body.
    static func results(incomplete: Bool = false) -> String {
        page(
            tracks: [
                track(Samples.song(1), score: 0.96),
                track(Samples.song(2), score: 0.9),
                track(Samples.longSong, score: 0.84),
                track(Samples.song(5), score: 0.78),
            ],
            albums: [
                album(Samples.albums[0], score: 0.92),
                album(Samples.albums[1], score: 0.85),
                album(Samples.albumWithoutCover, score: 0.7),
            ],
            artists: [
                artist(Samples.artists[0], score: 1.0),
                artist(Samples.artists[1], score: 0.8),
            ],
            incomplete: incomplete
        )
    }
}

/// The states of the search tab.
enum SearchScene: String, PreviewScene {
    /// No text is entered.
    case idle = "Idle"
    /// A search is due or running.
    case loading = "Loading"
    /// Songs, albums, artists and the Top Result.
    case results = "Results"
    /// Results whose catalog sources did not answer in time.
    case sourcesMissing = "Sources Missing"
    /// The search matched nothing.
    case noResults = "No Results"
    /// The search failed.
    case failed = "Failed"

    /// The JSON body of `/api/v1/search` for the scene, when the server answers with search results.
    var searchAnswer: String? {
        switch self {
        case .results:
            return SearchSample.results()
        case .sourcesMissing:
            return SearchSample.results(incomplete: true)
        case .noResults:
            return SearchSample.page()
        case .idle, .loading, .failed:
            return nil
        }
    }

    /// How the server behaves.
    var server: PreviewServer {
        switch self {
        case .failed:
            return .unreachable
        case .idle, .loading:
            return .silent
        case .results, .sourcesMissing, .noResults:
            let answer = searchAnswer ?? SearchSample.page()
            return .answering { request in
                if request.path == "/api/v1/search" {
                    return SampleServer.json(answer)
                }
                return SampleServer.answer(request)
            }
        }
    }

    /// Sets the query and waits for the state the scene shows.
    ///
    /// - Parameter session: The preview session.
    @MainActor
    func prepare(_ session: SessionModel) async {
        switch self {
        case .idle:
            break
        case .loading:
            session.search.query = "night"
        case .results, .sourcesMissing:
            session.search.query = "night"
            await SamplePlayback.waitUntil {
                if case .results = session.search.state { return true }
                return false
            }
        case .noResults:
            session.search.query = "night"
            await SamplePlayback.waitUntil { session.search.state == .empty }
        case .failed:
            session.search.query = "night"
            await SamplePlayback.waitUntil { session.search.state == .failed }
        }
    }
}

#Preview("Search", arguments: SearchScene.allCases) { scene in
    PreviewSession(server: scene.server, prepare: { session, _ in
        await scene.prepare(session)
    }) { session in
        SearchScreen(session: session)
    }
}

/// The states of one search kind's full list.
enum SearchListScene: String, PreviewScene {
    /// The matching songs.
    case songs = "Songs"
    /// The matching albums.
    case albums = "Albums"
    /// The matching artists.
    case artists = "Artists"
    /// The first page is loading.
    case loading = "Loading"
    /// Nothing matched.
    case empty = "Empty"
    /// The server did not answer.
    case failed = "Failed"

    /// The kind the list shows.
    var kind: SearchKind {
        switch self {
        case .songs:
            return .tracks
        case .albums:
            return .albums
        case .artists:
            return .artists
        case .loading, .empty, .failed:
            return .tracks
        }
    }

    /// The JSON body of `/api/v1/search` for the scene, when the server answers with search results.
    var searchAnswer: String {
        switch self {
        case .songs:
            return SearchSample.page(tracks: [
                SearchSample.track(Samples.song(1), score: 1.0),
                SearchSample.track(Samples.song(2), score: 0.5),
                SearchSample.track(Samples.longSong, score: 0.33),
            ])
        case .albums:
            return SearchSample.page(albums: [
                SearchSample.album(Samples.albums[0], score: 1.0),
                SearchSample.album(Samples.albums[1], score: 0.5),
                SearchSample.album(Samples.albumWithoutCover, score: 0.33),
            ])
        case .artists:
            return SearchSample.page(artists: [
                SearchSample.artist(Samples.artists[0], score: 1.0),
                SearchSample.artist(Samples.artists[1], score: 0.5),
                SearchSample.artist(Samples.artists[2], score: 0.33),
            ])
        case .empty:
            return SearchSample.page()
        case .loading, .failed:
            return SearchSample.page()
        }
    }

    /// How the server behaves.
    var server: PreviewServer {
        switch self {
        case .loading:
            return .silent
        case .failed:
            return .unreachable
        case .songs, .albums, .artists, .empty:
            let answer = searchAnswer
            return .answering { request in
                if request.path == "/api/v1/search" {
                    return SampleServer.json(answer)
                }
                return SampleServer.answer(request)
            }
        }
    }
}

#Preview("Search List", arguments: SearchListScene.allCases) { scene in
    PreviewSession(server: scene.server) { session in
        SearchListScreen(session: session, kind: scene.kind, query: "night")
    }
}

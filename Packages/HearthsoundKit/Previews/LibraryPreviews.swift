// SPDX-License-Identifier: MPL-2.0
// LibraryPreviews: the Library tab and its albums, artists, songs, playlists and liked screens in each state.
import Foundation
import HSScreens
import HSStore
import SwiftUI
@testable import HSUI

/// The states of the library lists.
enum LibraryListScene: String, PreviewScene {
    /// The first load.
    case loading = "Loading"
    /// The stored content.
    case filled = "Filled"
    /// Nothing was stored yet.
    case empty = "Empty"
    /// The server did not answer.
    case failed = "Failed"

    /// How the server behaves.
    var server: PreviewServer {
        self == .failed ? .unreachable : .silent
    }

    /// Whether the session refreshes itself as after a real sign-in.
    var starts: Bool {
        self == .failed
    }

    /// Picks the store function of the scene.
    ///
    /// - Parameters:
    ///   - filled: Stores the sample content.
    ///   - empty: Stores the empty answer.
    /// - Returns: The fill closure of the preview session.
    @MainActor
    func fill(
        filled: @escaping @MainActor (LibraryStore) async -> Void,
        empty: @escaping @MainActor (LibraryStore) async -> Void
    ) -> @MainActor (LibraryStore) async -> Void {
        switch self {
        case .filled:
            return filled
        case .empty:
            return empty
        case .loading, .failed:
            return { _ in }
        }
    }
}

#Preview("Library") {
    PreviewSession(server: .answering { request in
        if request.path.hasSuffix("/rest/hsGetAcquisitions") {
            return SampleServer.acquisitionsAnswer([
                SampleServer.acquisition("ac_1", target: "tr_3", state: "downloading", extra: "\"percent\":40"),
            ])
        }
        return SampleServer.answer(request)
    }, prepare: { session, _ in
        await session.fetches.refresh()
    }) { session in
        LibraryScreen(session: session)
    }
}

#Preview("Albums", arguments: LibraryListScene.allCases) { scene in
    PreviewSession(
        server: scene.server,
        starts: scene.starts,
        fill: scene.fill(filled: Samples.filledAlbums, empty: Samples.emptyAlbums)
    ) { AlbumsScreen(session: $0) }
}

#Preview("Artists", arguments: LibraryListScene.allCases) { scene in
    PreviewSession(
        server: scene.server,
        starts: scene.starts,
        fill: scene.fill(filled: Samples.filledArtists, empty: Samples.emptyArtists)
    ) { ArtistsScreen(session: $0) }
}

#Preview("Songs", arguments: LibraryListScene.allCases) { scene in
    PreviewSession(
        server: scene.server,
        starts: scene.starts,
        fill: scene.fill(filled: Samples.filledSongs, empty: Samples.emptySongs)
    ) { SongsScreen(session: $0) }
}

#Preview("Playlists", arguments: LibraryListScene.allCases) { scene in
    PreviewSession(
        server: scene.server,
        starts: scene.starts,
        fill: scene.fill(filled: Samples.filledPlaylists, empty: Samples.emptyPlaylists)
    ) { PlaylistsScreen(session: $0) }
}

#Preview("Liked", arguments: LibraryListScene.allCases) { scene in
    PreviewSession(
        server: scene.server,
        starts: scene.starts,
        fill: scene.fill(filled: Samples.filledLiked, empty: Samples.emptyLiked)
    ) { LikedScreen(session: $0) }
}

#Preview("Liked Albums", arguments: LibraryListScene.allCases) { scene in
    PreviewSession(
        server: scene.server,
        starts: scene.starts,
        fill: scene.fill(filled: Samples.filledLikedAlbums, empty: Samples.emptyLikedAlbums)
    ) { LikedAlbumsScreen(session: $0) }
}

#Preview("Liked Artists", arguments: LibraryListScene.allCases) { scene in
    PreviewSession(
        server: scene.server,
        starts: scene.starts,
        fill: scene.fill(filled: Samples.filledLikedArtists, empty: Samples.emptyLikedArtists)
    ) { LikedArtistsScreen(session: $0) }
}

// SPDX-License-Identifier: MPL-2.0
// PlaylistPreviews: the Add to Playlist sheet, the new playlist form and the edit sheet.
import Foundation
import HSModel
import HSScreens
import HSStore
import SwiftUI
@testable import HSUI

/// The states of the Add to Playlist sheet.
enum AddToPlaylistScene: String, PreviewScene {
    /// The listener's own playlists.
    case filled = "Filled"
    /// No playlist exists yet.
    case empty = "Empty"
    /// The playlists could not be loaded.
    case failed = "Failed"

    /// How the server behaves.
    var server: PreviewServer {
        self == .failed ? .unreachable : .silent
    }

    /// Stores the content the sheet shows.
    var fill: @MainActor (LibraryStore) async -> Void {
        switch self {
        case .filled:
            return Samples.filledPlaylists
        case .empty:
            return Samples.emptyPlaylists
        case .failed:
            return { _ in }
        }
    }
}

#Preview("Add to Playlist", arguments: AddToPlaylistScene.allCases) { scene in
    PreviewSession(
        chrome: .none,
        server: scene.server,
        fill: scene.fill
    ) { session in
        AddToPlaylistSheet(session: session, addition: .song(Samples.librarySongs[0]))
    }
}

#Preview("New Playlist") {
    PreviewSession(chrome: .none, server: .silent, fill: Samples.filledPlaylists) { session in
        NewPlaylistForm(session: session) { _ in }
    }
}

#Preview("Playlist Edit") {
    PreviewSession(chrome: .none, server: .silent, fill: Samples.filledPlaylist) { session in
        PlaylistEditSheet(
            session: session,
            model: session.playlists.edit(
                Samples.playlist,
                songs: Array(Samples.librarySongs.prefix(6))
            ),
            onSaved: {}
        )
    }
}

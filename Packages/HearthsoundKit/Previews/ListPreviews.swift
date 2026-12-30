// SPDX-License-Identifier: MPL-2.0
// ListPreviews: the library lists, the lists opened from Home and the album, artist and playlist pages, each empty
// and failed.
import Foundation
import HSModel
import HSScreens
import HSStore
import HSTestSupport
import SwiftUI
@testable import HSUI

#Preview("Albums Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyAlbums) { AlbumsScreen(session: $0) }
}

#Preview("Albums Failed") {
    PreviewSession(server: .unreachable, starts: true) { AlbumsScreen(session: $0) }
}

#Preview("Artists Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyArtists) { ArtistsScreen(session: $0) }
}

#Preview("Artists Failed") {
    PreviewSession(server: .unreachable, starts: true) { ArtistsScreen(session: $0) }
}

#Preview("Songs Empty") {
    PreviewSession(server: .silent, fill: Samples.emptySongs) { SongsScreen(session: $0) }
}

#Preview("Songs Failed") {
    PreviewSession(server: .unreachable, starts: true) { SongsScreen(session: $0) }
}

#Preview("Playlists Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyPlaylists) { PlaylistsScreen(session: $0) }
}

#Preview("Playlists Failed") {
    PreviewSession(server: .unreachable, starts: true) { PlaylistsScreen(session: $0) }
}

#Preview("Liked Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyLiked) { LikedScreen(session: $0) }
}

#Preview("Liked Failed") {
    PreviewSession(server: .unreachable, starts: true) { LikedScreen(session: $0) }
}

#Preview("Liked Albums Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyLikedAlbums) { LikedAlbumsScreen(session: $0) }
}

#Preview("Liked Albums Failed") {
    PreviewSession(server: .unreachable, starts: true) { LikedAlbumsScreen(session: $0) }
}

#Preview("Liked Artists Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyLikedArtists) { LikedArtistsScreen(session: $0) }
}

#Preview("Liked Artists Failed") {
    PreviewSession(server: .unreachable, starts: true) { LikedArtistsScreen(session: $0) }
}

#Preview("Home List Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyRecent) {
        HomeListScreen(session: $0, section: .recentlyPlayed)
    }
}

#Preview("Home List Failed") {
    PreviewSession(server: .unreachable, starts: true) {
        HomeListScreen(session: $0, section: .recentlyPlayed)
    }
}

#Preview("Top Songs Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyTopSongs) {
        TopSongsScreen(session: $0, artistID: "ar_1", name: "Sample Artist")
    }
}

#Preview("Top Songs Failed") {
    PreviewSession(server: .unreachable, starts: true) {
        TopSongsScreen(session: $0, artistID: "ar_1", name: "Sample Artist")
    }
}

#Preview("Search List Empty") {
    PreviewSession(server: .answering { _ in
        StubResponse.data(
            Data(
                #"{"tracks":[],"albums":[],"artists":[],"nextCursor":null,"incomplete":false}"#.utf8
            ),
            status: 200,
            headers: ["Content-Type": "application/json"]
        )
    }) {
        SearchListScreen(session: $0, kind: .tracks, query: "zzz")
    }
}

#Preview("Search List Failed") {
    PreviewSession(server: .unreachable, starts: true) {
        SearchListScreen(session: $0, kind: .tracks, query: "zzz")
    }
}

#Preview("Album Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyAlbum) {
        AlbumScreen(session: $0, albumID: "al_1")
    }
}

#Preview("Album Failed") {
    PreviewSession(server: .unreachable, starts: true) {
        AlbumScreen(session: $0, albumID: "al_1")
    }
}

#Preview("Artist Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyArtist) {
        ArtistScreen(session: $0, artistID: "ar_1")
    }
}

#Preview("Artist Failed") {
    PreviewSession(server: .unreachable, starts: true) {
        ArtistScreen(session: $0, artistID: "ar_1")
    }
}

#Preview("Playlist Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyPlaylist) {
        PlaylistScreen(session: $0, playlistID: "pl_1")
    }
}

#Preview("Playlist Failed") {
    PreviewSession(server: .unreachable, starts: true) {
        PlaylistScreen(session: $0, playlistID: "pl_1")
    }
}

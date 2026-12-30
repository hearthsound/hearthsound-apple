// SPDX-License-Identifier: MPL-2.0
// Samples: made-up albums and songs for previews, and functions that store them where Home reads them.
import Foundation
import HSModel
import HSStore

/// Sample content for previews.
enum Samples {
    /// Eight albums by one artist, from 2001 to 2008.
    static let albums = (1...8).map { number in
        Album(id: "al_\(number)", title: "Sample Album \(number)", artistLine: "Sample Artist", year: 2000 + number)
    }

    /// Eight songs; the server has yet to fetch the third.
    static let songs = (1...8).map { number in
        Song(
            id: "tr_\(number)",
            title: "Sample Song \(number)",
            artists: [ArtistCredit(id: "ar_1", name: "Sample Artist")],
            albumID: "al_1",
            albumTitle: "Sample Album 1",
            duration: 200,
            availability: number == 3 ? .remote : .local
        )
    }

    /// Stores an answer without content for every section Home shows at first.
    @MainActor
    static func emptyHome(_ library: LibraryStore) async {
        await library.replaceRecent([])
        await library.replacePlaylists([])
        await library.replaceSongs([], in: .liked, revision: nil)
        for section in HomeLayout.standard.shownSections {
            await library.replacePage(HomeShelf(), key: .home(section))
        }
    }

    /// Stores four recently played albums and fills every album shelf Home shows at first.
    @MainActor
    static func filledHome(_ library: LibraryStore) async {
        await emptyHome(library)
        await library.replaceRecent(albums.prefix(4).map { album in
            RecentItem(
                kind: .album,
                itemID: album.id,
                title: album.title,
                subtitle: album.artistLine,
                playedAt: .now,
                year: album.year
            )
        })
        let shelf = HomeShelf(items: albums.map { .album($0) })
        for section in HomeLayout.standard.shownSections where section.kind == .album {
            await library.replacePage(shelf, key: .home(section))
        }
    }

    /// One sample playlist with no songs.
    static let playlist = Playlist(id: "pl_1", name: "Sample Playlist")

    /// Stores an answer without any albums.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyAlbums(_ library: LibraryStore) async {
        await library.replaceAlbums([])
    }

    /// Stores an answer without any artists.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyArtists(_ library: LibraryStore) async {
        await library.replaceArtists([])
    }

    /// Stores an answer without any songs in the library's title order.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptySongs(_ library: LibraryStore) async {
        await library.replaceSongs([], in: .library(.sorted(.title)), revision: nil)
    }

    /// Stores an answer without any playlists.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyPlaylists(_ library: LibraryStore) async {
        await library.replacePlaylists([])
    }

    /// Stores empty liked shelves and an empty liked song list.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyLiked(_ library: LibraryStore) async {
        await emptyLikedAlbums(library)
        await emptyLikedArtists(library)
        await library.replaceSongs([], in: .liked, revision: nil)
    }

    /// Stores an empty liked albums shelf.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyLikedAlbums(_ library: LibraryStore) async {
        await library.replacePage(HomeShelf(), key: .home(.likedAlbums))
    }

    /// Stores an empty liked artists shelf.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyLikedArtists(_ library: LibraryStore) async {
        await library.replacePage(HomeShelf(), key: .home(.likedArtists))
    }

    /// Stores an answer without any recently played items.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyRecent(_ library: LibraryStore) async {
        await library.replaceRecent([])
    }

    /// Stores an answer without any top songs for the sample artist.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyTopSongs(_ library: LibraryStore) async {
        await library.replaceSongs([], in: .artistTop("ar_1"), revision: nil)
    }

    /// Stores one album page without any songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyAlbum(_ library: LibraryStore) async {
        await library.replacePage(
            AlbumDetail(
                id: "al_1",
                title: "Sample Album 1",
                artistLine: "Sample Artist",
                artists: [ArtistCredit(id: "ar_1", name: "Sample Artist")]
            ),
            key: .album("al_1")
        )
        await library.replaceSongs([], in: .album("al_1"), revision: nil)
    }

    /// Stores one artist page with nothing on it.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyArtist(_ library: LibraryStore) async {
        await library.replacePage(
            ArtistDetail(id: "ar_1", name: "Sample Artist"),
            key: .artist("ar_1")
        )
        await library.replaceSongs([], in: .artistPreview("ar_1"), revision: nil)
    }

    /// Stores one playlist page without any songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyPlaylist(_ library: LibraryStore) async {
        await library.replacePlaylists([playlist])
        await library.replaceSongs([], in: .playlist(playlist.id), revision: nil)
    }
}

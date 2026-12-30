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
}

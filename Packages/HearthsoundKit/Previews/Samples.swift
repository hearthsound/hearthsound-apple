// SPDX-License-Identifier: MPL-2.0
// Samples: made-up albums, artists, songs and playlists for previews, and functions that store them where screens read them.
import Foundation
import HSModel
import HSStore

/// Sample content for previews.
enum Samples {
    /// One sample album of the twelve that have covers, from 2001 to 2012.
    ///
    /// - Parameter number: The album's number, from 1 to 12.
    /// - Returns: The album.
    static func album(_ number: Int) -> Album {
        Album(
            id: "al_\(number)",
            title: "Sample Album \(number)",
            artistLine: "Sample Artist",
            year: 2000 + number,
            artistIDs: ["ar_1"],
            inLibrary: true
        )
    }

    /// Twelve albums by one artist, from 2001 to 2012.
    static let albums: [Album] = (1...12).map { album($0) }

    /// An album without a generated cover.
    static let albumWithoutCover = Album(
        id: "al_none",
        title: "Album Without a Cover",
        artistLine: "No Cover Band",
        year: 2009,
        artistIDs: ["ar_2"],
        inLibrary: true
    )

    /// An album whose title and artist line are too long for one line.
    static let longAlbum = Album(
        id: "al_long",
        title: "A Very Long Album Title That Keeps Going Across the Width of Any Card",
        artistLine: "An Artist With a Very Long Name Indeed, Another Artist, and One More",
        year: 2011,
        artistIDs: ["ar_1"],
        inLibrary: true
    )

    /// Every sample album: the twelve with covers, one without and one with a long title.
    static let allAlbums: [Album] = albums + [albumWithoutCover, longAlbum]

    /// The names of the nine sample artists, in index order.
    private static let artistNames = [
        "Alder", "Briar", "Cinder", "Dune", "Ember", "Fable", "Garden", "Harbor", "Tide",
    ]

    /// Nine artists, one under each of the index letters A to H and T.
    static let artists: [Artist] = artistNames.enumerated().map { index, name in
        Artist(
            id: "ar_\(index + 1)",
            name: name,
            indexTitle: String(name.prefix(1)),
            inLibrary: true
        )
    }

    /// One sample song; the server has yet to fetch the third.
    ///
    /// - Parameter number: The song's number, from 1 to 12.
    /// - Returns: The song.
    static func song(_ number: Int) -> Song {
        Song(
            id: "tr_\(number)",
            title: "Sample Song \(number)",
            artists: [ArtistCredit(id: "ar_1", name: "Sample Artist")],
            albumID: "al_\(number)",
            albumTitle: "Sample Album \(number)",
            duration: 180 + TimeInterval(number * 2),
            availability: number == 3 ? .remote : .local,
            inLibrary: true,
            hasImage: true
        )
    }

    /// Twelve songs with covers; the third is not on the server yet.
    static let songs: [Song] = (1...12).map { song($0) }

    /// A song whose title and artist line are too long for one row.
    static let longSong = Song(
        id: "tr_long",
        title: "A Very Long Song Title That Keeps Going Across the Whole Row, Even When There Is Nothing More to Read",
        artists: [ArtistCredit(id: "ar_1", name: "An Artist With a Very Long Name Indeed")],
        albumID: "al_2",
        albumTitle: "Sample Album 2",
        duration: 214,
        availability: .local,
        inLibrary: true,
        hasImage: true
    )

    /// Every song of the library: the twelve samples and the one with a long title.
    static let librarySongs: [Song] = songs + [longSong]

    /// The song with the given id, when a sample has it, or a generic stored song for that id.
    ///
    /// - Parameter id: The song's client id.
    /// - Returns: The song.
    static func song(id: String) -> Song {
        if let found = librarySongs.first(where: { $0.id == id }) {
            return found
        }
        return Song(
            id: id,
            title: "Sample Song",
            artists: [ArtistCredit(id: "ar_1", name: "Sample Artist")],
            albumID: "al_1",
            albumTitle: "Sample Album 1",
            duration: 180,
            availability: .local,
            inLibrary: true,
            hasImage: true
        )
    }

    /// A playlist with four covers.
    static let playlist = Playlist(
        id: "pl_1",
        name: "Sample Playlist",
        songCount: 12,
        duration: 2400,
        covers: ["al_1", "al_2", "al_3", "al_4"],
        owner: "sam"
    )

    /// The first sample playlist, shared on the server.
    static let sharedPlaylist = Playlist(
        id: "pl_1",
        name: "Sample Playlist",
        songCount: 12,
        duration: 2400,
        covers: ["al_1", "al_2", "al_3", "al_4"],
        owner: "sam",
        isPublic: true
    )

    /// A playlist with one cover, owned by somebody else.
    static let smallPlaylist = Playlist(
        id: "pl_2",
        name: "Road Trip",
        songCount: 5,
        duration: 1000,
        covers: ["al_5"],
        owner: "other"
    )

    /// A playlist generated by a listening service.
    static let generatedPlaylist = Playlist(
        id: "pl_3",
        name: "Weekly Mix",
        songCount: 8,
        duration: 1500,
        covers: ["al_6", "al_7"],
        generatedBy: "ListenBrainz",
        expiresAt: Date(timeIntervalSince1970: 1_800_000_000),
        owner: "sam",
        isTemporary: true
    )

    /// Three sample playlists: one with four covers, one with one cover and one generated.
    static let playlists: [Playlist] = [playlist, smallPlaylist, generatedPlaylist]

    /// Sample genres with song counts: a dozen top-level names and a few unusual tags.
    static let genres: [Genre] = [
        Genre(name: "rock", songCount: 600, albumCount: 120),
        Genre(name: "pop", songCount: 450, albumCount: 90),
        Genre(name: "alternative", songCount: 380, albumCount: 76),
        Genre(name: "hip hop", songCount: 350, albumCount: 70),
        Genre(name: "jazz", songCount: 320, albumCount: 64),
        Genre(name: "electronic", songCount: 280, albumCount: 56),
        Genre(name: "folk", songCount: 240, albumCount: 48),
        Genre(name: "classical", songCount: 210, albumCount: 42),
        Genre(name: "metal", songCount: 190, albumCount: 38),
        Genre(name: "indie", songCount: 170, albumCount: 34),
        Genre(name: "r&b", songCount: 160, albumCount: 32),
        Genre(name: "singer-songwriter", songCount: 120, albumCount: 24),
        Genre(name: "art pop", songCount: 90, albumCount: 18),
        Genre(name: "contemporary r&b", songCount: 80, albumCount: 16),
        Genre(name: "electroacoustic", songCount: 40, albumCount: 8),
        Genre(name: "progressive psychedelic rock", songCount: 30, albumCount: 6),
    ]

    /// Four sample stations: from a song, an artist, a genre and a playlist.
    static let stations: [Station] = [
        Station(
            seed: .track("tr_1"),
            title: "Sample Song 1 Radio",
            subtitle: "Because you listened to Sample Artist",
            covers: ["al_1", "al_2", "al_3", "al_4"]
        ),
        Station(
            seed: .artist("ar_1"),
            title: "Sample Artist Radio",
            subtitle: "Based on your listening",
            covers: ["al_1", "al_2"]
        ),
        Station(
            seed: .genre("rock"),
            title: "Rock Radio",
            subtitle: "Sample Artist, Alba and more",
            covers: ["al_3", "al_5", "al_6", "al_7"]
        ),
        Station(
            seed: .playlist("pl_1"),
            title: "Sample Playlist Radio",
            subtitle: "",
            covers: ["al_8", "al_9"]
        ),
    ]

    /// Recently played items: a station, albums, an artist and playlists.
    static let recentItems: [RecentItem] = [
        RecentItem(
            kind: .station,
            itemID: "genre:rock",
            title: "Rock Radio",
            subtitle: "Sample Artist, Alba and more",
            playedAt: .now.addingTimeInterval(60),
            covers: ["al_3", "al_5", "al_6", "al_7"]
        ),
        RecentItem(
            kind: .album,
            itemID: "al_1",
            title: "Sample Album 1",
            subtitle: "Sample Artist",
            playedAt: .now,
            year: 2001
        ),
        RecentItem(
            kind: .playlist,
            itemID: "pl_2",
            title: "Road Trip",
            subtitle: "Sample Artist",
            playedAt: .now.addingTimeInterval(-3600),
            covers: ["al_5"],
            songCount: 5
        ),
        RecentItem(
            kind: .artist,
            itemID: "ar_2",
            title: "Briar",
            subtitle: "Artist",
            playedAt: .now.addingTimeInterval(-7200)
        ),
        RecentItem(
            kind: .album,
            itemID: "al_4",
            title: "Sample Album 4",
            subtitle: "Sample Artist",
            playedAt: .now.addingTimeInterval(-10800),
            year: 2004
        ),
    ]

    /// The album page of the first sample album, with songs and more by its artist.
    ///
    /// - Parameters:
    ///   - id: The album's client id.
    ///   - isComplete: Whether the stored data covers the page; false shows the songs still loading.
    /// - Returns: The album detail.
    static func albumDetail(id: String = "al_1", isComplete: Bool = true) -> AlbumDetail {
        let album = allAlbums.first { $0.id == id } ?? album(1)
        return AlbumDetail(
            id: album.id,
            title: album.title,
            artistLine: album.artistLine,
            artists: [ArtistCredit(id: "ar_1", name: album.artistLine)],
            releaseDate: "2001-03-14",
            year: album.year,
            albumType: "album",
            trackCount: 6,
            duration: 1240,
            inLibrary: true,
            moreByArtist: Array(albums.dropFirst().prefix(4)),
            isComplete: isComplete
        )
    }

    /// The artist page of the first sample artist, with a biography, links, albums and similar artists.
    ///
    /// - Parameters:
    ///   - id: The artist's client id.
    ///   - isComplete: Whether the stored data covers the page.
    /// - Returns: The artist detail.
    static func artistDetail(id: String = "ar_1", isComplete: Bool = true) -> ArtistDetail {
        let artist = artists.first { $0.id == id } ?? artists[0]
        return ArtistDetail(
            id: artist.id,
            name: artist.name,
            biography: """
            Alder began as a home recording project in a small coastal town. The first album was mixed at night \
            and pressed in a short run that sold out at the local record shop. Later records added strings, \
            a rhythm section and a second singer, while the songs kept the same quiet rooms and long evenings \
            that filled the first one.
            """,
            links: [
                ArtistLink(kind: "homepage", url: "https://example.com/alder"),
                ArtistLink(kind: "wikipedia", url: "https://example.com/wiki/alder"),
            ],
            inLibrary: true,
            albums: Array(albums.prefix(4)),
            similarArtists: Array(artists.dropFirst().prefix(5)),
            isComplete: isComplete
        )
    }

    /// Fills Home like `filledHome`, with the recent items led by an artist,
    /// then a long-titled album, a playlist and an album.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func artistFirstHome(_ library: LibraryStore) async {
        await filledHome(library)
        let artist = artists[1]
        let long = longAlbum
        let list = playlist
        let secondAlbum = album(2)
        await library.replaceRecent([
            RecentItem(
                kind: .artist,
                itemID: artist.id,
                title: artist.name,
                subtitle: "Artist",
                playedAt: .now
            ),
            RecentItem(
                kind: .album,
                itemID: long.id,
                title: long.title,
                subtitle: long.artistLine,
                playedAt: .now.addingTimeInterval(-3600),
                year: long.year
            ),
            RecentItem(
                kind: .playlist,
                itemID: list.id,
                title: list.name,
                subtitle: "Sample Artist",
                playedAt: .now.addingTimeInterval(-7200),
                covers: list.covers,
                songCount: list.songCount
            ),
            RecentItem(
                kind: .album,
                itemID: secondAlbum.id,
                title: secondAlbum.title,
                subtitle: secondAlbum.artistLine,
                playedAt: .now.addingTimeInterval(-10800),
                year: secondAlbum.year
            ),
        ])
    }

    /// Stores an answer without content for every section Home shows at first.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyHome(_ library: LibraryStore) async {
        await library.replaceRecent([])
        await library.replacePlaylists([])
        await library.replaceSongs([], in: .liked, revision: nil)
        await library.replaceSongs([], in: .random, revision: nil)
        for section in HomeSection.allCases {
            await library.replacePage(HomeShelf(), key: .home(section))
        }
    }

    /// Fills every section Home can show: recent items, albums, artists, playlists and songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledHome(_ library: LibraryStore) async {
        await library.replaceRecent(recentItems)
        await library.replacePlaylists(playlists)
        await library.replaceSongs(Array(librarySongs.prefix(5)), in: .liked, revision: nil)
        await library.replaceSongs(Array(librarySongs.suffix(5)), in: .random, revision: nil)
        let albumShelf = HomeShelf(items: albums.map { .album($0) })
        let likedAlbumShelf = HomeShelf(items: albums.prefix(4).map { .album($0) })
        let likedArtistShelf = HomeShelf(items: artists.prefix(4).map { .artist($0) })
        for section in HomeSection.allCases {
            switch section {
            case .recentlyPlayed, .generatedPlaylists, .likedSongs, .randomSongs:
                break
            case .likedAlbums:
                await library.replacePage(likedAlbumShelf, key: .home(section))
            case .likedArtists:
                await library.replacePage(likedArtistShelf, key: .home(section))
            case .recommendedStations:
                await library.replacePage(
                    HomeShelf(items: stations.map { .station($0) }),
                    key: .home(section)
                )
            case .becauseYouListen:
                await library.replacePage(
                    HomeShelf(items: albums.dropFirst().prefix(8).map { .album($0) }, seedName: "Sample Artist"),
                    key: .home(section)
                )
            default:
                await library.replacePage(albumShelf, key: .home(section))
            }
        }
    }

    /// Stores an answer without any albums.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyAlbums(_ library: LibraryStore) async {
        await library.replaceAlbums([])
    }

    /// Stores the sample albums, one without a cover and one with a long title.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledAlbums(_ library: LibraryStore) async {
        await library.replaceAlbums(allAlbums)
    }

    /// Stores an answer without any artists.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyArtists(_ library: LibraryStore) async {
        await library.replaceArtists([])
    }

    /// Stores the nine sample artists.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledArtists(_ library: LibraryStore) async {
        await library.replaceArtists(artists)
    }

    /// Stores an answer without any songs in the library's title order.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptySongs(_ library: LibraryStore) async {
        await library.replaceSongs([], in: .library(.sorted(.title)), revision: nil)
    }

    /// Stores the sample songs in the library's title order.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledSongs(_ library: LibraryStore) async {
        await library.replaceSongs(librarySongs, in: .library(.sorted(.title)), revision: nil)
    }

    /// Stores an answer without any playlists.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyPlaylists(_ library: LibraryStore) async {
        await library.replacePlaylists([])
    }

    /// Stores the three sample playlists.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledPlaylists(_ library: LibraryStore) async {
        await library.replacePlaylists(playlists)
    }

    /// Stores an answer without any genres.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyGenres(_ library: LibraryStore) async {
        await library.replacePage([Genre](), key: .genres)
    }

    /// Stores the sample genres.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledGenres(_ library: LibraryStore) async {
        await library.replacePage(genres, key: .genres)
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

    /// Stores filled liked shelves and liked songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledLiked(_ library: LibraryStore) async {
        await filledLikedAlbums(library)
        await filledLikedArtists(library)
        await library.replaceSongs(Array(librarySongs.prefix(6)), in: .liked, revision: nil)
    }

    /// Stores an empty liked albums shelf.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyLikedAlbums(_ library: LibraryStore) async {
        await library.replacePage(HomeShelf(), key: .home(.likedAlbums))
    }

    /// Stores a liked albums shelf with the first sample albums.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledLikedAlbums(_ library: LibraryStore) async {
        await library.replacePage(
            HomeShelf(items: albums.prefix(6).map { .album($0) }),
            key: .home(.likedAlbums)
        )
    }

    /// Stores an empty liked artists shelf.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyLikedArtists(_ library: LibraryStore) async {
        await library.replacePage(HomeShelf(), key: .home(.likedArtists))
    }

    /// Stores a liked artists shelf with the first sample artists.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledLikedArtists(_ library: LibraryStore) async {
        await library.replacePage(
            HomeShelf(items: artists.prefix(6).map { .artist($0) }),
            key: .home(.likedArtists)
        )
    }

    /// Stores an answer without any recently played items.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyRecent(_ library: LibraryStore) async {
        await library.replaceRecent([])
    }

    /// Stores the sample recently played items.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledRecent(_ library: LibraryStore) async {
        await library.replaceRecent(recentItems)
    }

    /// Stores the sample items of one Home section's full list.
    ///
    /// - Parameters:
    ///   - library: The library store of the preview.
    ///   - section: The section whose list is shown.
    @MainActor
    static func filledHomeList(_ library: LibraryStore, section: HomeSection) async {
        switch section {
        case .recentlyPlayed:
            await library.replaceRecent(recentItems)
        case .generatedPlaylists:
            await library.replacePlaylists(playlists)
        case .likedSongs:
            await library.replaceSongs(librarySongs, in: .liked, revision: nil)
        case .randomSongs:
            await library.replaceSongs(librarySongs, in: .random, revision: nil)
        case .likedAlbums:
            await filledLikedAlbums(library)
        case .likedArtists:
            await filledLikedArtists(library)
        default:
            await library.replacePage(
                HomeShelf(items: albums.map { .album($0) }),
                key: .homeList(section)
            )
        }
    }

    /// Stores the empty answer of one Home section's full list.
    ///
    /// - Parameters:
    ///   - library: The library store of the preview.
    ///   - section: The section whose list is shown.
    @MainActor
    static func emptyHomeList(_ library: LibraryStore, section: HomeSection) async {
        switch section {
        case .recentlyPlayed:
            await library.replaceRecent([])
        case .generatedPlaylists:
            await library.replacePlaylists([])
        case .likedSongs:
            await library.replaceSongs([], in: .liked, revision: nil)
        case .randomSongs:
            await library.replaceSongs([], in: .random, revision: nil)
        case .likedAlbums:
            await emptyLikedAlbums(library)
        case .likedArtists:
            await emptyLikedArtists(library)
        default:
            await library.replacePage(HomeShelf(), key: .homeList(section))
        }
    }

    /// Stores an answer without any top songs for the sample artist.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyTopSongs(_ library: LibraryStore) async {
        await library.replaceSongs([], in: .artistTop("ar_1"), revision: nil)
    }

    /// Stores the sample artist's top songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledTopSongs(_ library: LibraryStore) async {
        await library.replaceSongs(librarySongs, in: .artistTop("ar_1"), revision: nil)
    }

    /// Stores one album page without any songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyAlbum(_ library: LibraryStore) async {
        await library.replacePage(albumDetail(), key: .album("al_1"))
        await library.replaceSongs([], in: .album("al_1"), revision: nil)
    }

    /// Stores the first sample album's page and its songs.
    ///
    /// - Parameters:
    ///   - library: The library store of the preview.
    ///   - isComplete: Whether the stored album page covers the whole release.
    @MainActor
    static func filledAlbum(_ library: LibraryStore, isComplete: Bool = true) async {
        await library.replacePage(albumDetail(isComplete: isComplete), key: .album("al_1"))
        await library.replaceSongs(Array(songs.prefix(6)), in: .album("al_1"), revision: nil)
    }

    /// Stores an incomplete album page whose songs have not arrived yet.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func pendingAlbumSongs(_ library: LibraryStore) async {
        await library.replacePage(albumDetail(isComplete: false), key: .album("al_1"))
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

    /// Stores the first sample artist's page and its top songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledArtist(_ library: LibraryStore) async {
        await library.replacePage(artistDetail(), key: .artist("ar_1"))
        await library.replaceSongs(Array(songs.prefix(5)), in: .artistPreview("ar_1"), revision: nil)
    }

    /// Stores the first sample artist's page with a biography short enough to
    /// show without a More button.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func shortBiographyArtist(_ library: LibraryStore) async {
        let full = artistDetail()
        let detail = ArtistDetail(
            id: full.id,
            name: full.name,
            biography: "Alder is a singer and songwriter.",
            links: full.links,
            inLibrary: full.inLibrary,
            feedback: full.feedback,
            albums: full.albums,
            similarArtists: full.similarArtists,
            isComplete: full.isComplete
        )
        await library.replacePage(detail, key: .artist("ar_1"))
        await library.replaceSongs(Array(songs.prefix(5)), in: .artistPreview("ar_1"), revision: nil)
    }

    /// Stores the first sample playlist's page without songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func emptyPlaylist(_ library: LibraryStore) async {
        await library.replacePlaylists([playlist])
        await library.replaceSongs([], in: .playlist(playlist.id), revision: nil)
    }

    /// Stores the three sample playlists and the first playlist's songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledPlaylist(_ library: LibraryStore) async {
        await library.replacePlaylists(playlists)
        await library.replaceSongs(librarySongs, in: .playlist(playlist.id), revision: nil)
    }

    /// Stores the first sample playlist shared and its songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledSharedPlaylist(_ library: LibraryStore) async {
        await library.replacePlaylists([sharedPlaylist, smallPlaylist, generatedPlaylist])
        await library.replaceSongs(librarySongs, in: .playlist(sharedPlaylist.id), revision: nil)
    }

    /// Stores somebody else's sample playlist and its songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledOtherPlaylist(_ library: LibraryStore) async {
        await library.replacePlaylists([smallPlaylist, playlist, generatedPlaylist])
        await library.replaceSongs(librarySongs, in: .playlist(smallPlaylist.id), revision: nil)
    }

    /// Stores the generated sample playlist and its songs.
    ///
    /// - Parameter library: The library store of the preview.
    @MainActor
    static func filledGeneratedPlaylist(_ library: LibraryStore) async {
        await library.replacePlaylists(playlists)
        await library.replaceSongs(Array(librarySongs.prefix(8)), in: .playlist(generatedPlaylist.id), revision: nil)
    }
}

// SPDX-License-Identifier: MPL-2.0
// LikedScreen: the liked albums and artists shelves, liked songs, and their full grids.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// What the liked page shows: the liked albums, liked artists and liked songs.
struct LikedPage: Equatable, Sendable {
    /// The liked albums.
    var albums: [Album]
    /// The liked artists.
    var artists: [Artist]
    /// The liked songs.
    var songs: [Song]
}

/// The Liked screen: liked albums and artists shelves, then the liked songs.
struct LikedScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var part: LibraryPart<LikedPage>

    /// Creates the screen and its part.
    init(session: SessionModel) {
        self.session = session
        @MainActor func makeStream() -> AsyncStream<LikedPage?> {
            let albumsStream = session.library.page(HomeShelf.self, key: .home(.likedAlbums))
            let artistsStream = session.library.page(HomeShelf.self, key: .home(.likedArtists))
            let songsStream = session.library.songStream(in: .liked)
            let pairs = LibraryStreams.combine(albumsStream, artistsStream) { albums, artists in
                guard albums != nil || artists != nil else {
                    return nil as PairBox<HomeShelf, HomeShelf>?
                }
                return PairBox(albums, artists)
            }
            return LibraryStreams.combine(pairs, songsStream) { pair, songs -> LikedPage? in
                guard pair != nil || songs != nil else { return nil }
                let albums = (pair?.first?.items ?? []).compactMap { item -> Album? in
                    if case .album(let album) = item { return album }
                    return nil
                }
                let artists = (pair?.second?.items ?? []).compactMap { item -> Artist? in
                    if case .artist(let artist) = item {
                        return artist
                    }
                    return nil
                }
                return LikedPage(albums: albums, artists: artists, songs: songs ?? [])
            }
        }
        _part = State(initialValue: LibraryPart<LikedPage>(
            stream: makeStream,
            refresh: {
                async let albums: HSError? = session.sync.refresh(.home(.likedAlbums))
                async let artists: HSError? = session.sync.refresh(.home(.likedArtists))
                let (albumsError, artistsError) = await (albums, artists)
                if let albumsError { return albumsError }
                if let artistsError { return artistsError }
                return await session.sync.refresh(.songs(.liked))
            }
        ))
    }

    /// The shelves and songs, or the empty state.
    var body: some View {
        PartView(session: session, part: part) { page in
            if page.albums.isEmpty, page.artists.isEmpty, page.songs.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("Nothing Liked Yet", bundle: #bundle)
                    } icon: {
                        Image(systemName: "heart")
                    }
                } description: {
                    Text(
                        "Use the heart on a song, album or artist to keep it here.",
                        bundle: #bundle
                    )
                }
            } else {
                content(page)
            }
        }
        .navigationTitle(Text("Liked", bundle: #bundle))
        .connectionStatus(session)
    }

    /// The liked shelves and the liked songs.
    private func content(_ page: LikedPage) -> some View {
        let labels = AlbumLabels(page.albums)
        return List {
            if !page.albums.isEmpty {
                Section {
                    Shelf(
                        title: String(localized: "Liked Albums", bundle: #bundle),
                        route: .likedAlbums
                    ) {
                        ForEach(page.albums) { album in
                            NavigationLink(value: Route.album(album.id)) {
                                AlbumCard(
                                    album: album,
                                    title: labels.titles[album.id] ?? album.title,
                                    subtitle: labels.subtitles[album.id] ?? album.artistLine,
                                    loader: session.artwork,
                                    width: 160
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                }
            }
            if !page.artists.isEmpty {
                Section {
                    Shelf(
                        title: String(localized: "Liked Artists", bundle: #bundle),
                        route: .likedArtists
                    ) {
                        ForEach(page.artists) { artist in
                            NavigationLink(value: Route.artist(artist.id)) {
                                ArtistCard(artist: artist, loader: session.artwork, width: 120)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                }
            }
            if !page.songs.isEmpty {
                Section {
                    ForEach(Array(page.songs.enumerated()), id: \.element.id) { index, song in
                        SongRow(song: song, session: session) {
                            session.playback.play(
                                page.songs,
                                startingAt: index,
                                shuffled: false,
                                source: .track(song.id)
                            )
                        }
                    }
                }
            }
        }
        .listSectionSpacing(24)
        .listStyle(.plain)
    }
}

/// The full grid of liked albums.
struct LikedAlbumsScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var part: LibraryPart<HomeShelf>

    /// Creates the screen and its part.
    init(session: SessionModel) {
        self.session = session
        _part = State(initialValue: LibraryPart<HomeShelf>(
            stream: { [library = session.library] in
                library.page(HomeShelf.self, key: .home(.likedAlbums))
            },
            refresh: { [sync = session.sync] in
                await sync.refresh(.home(.likedAlbums))
            }
        ))
    }

    /// The grid, or the empty state.
    var body: some View {
        PartView(session: session, part: part) { shelf in
            let albums = shelf.items.compactMap { item -> Album? in
                if case .album(let album) = item { return album }
                return nil
            }
            if albums.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Albums Yet", bundle: #bundle)
                    } icon: {
                        Image(systemName: "square.stack")
                    }
                } description: {
                    Text(
                        "Use the heart on a song, album or artist to keep it here.",
                        bundle: #bundle
                    )
                }
            } else {
                AlbumGrid(session: session, albums: albums, showsLibraryMark: false)
            }
        }
        .navigationTitle(Text("Liked Albums", bundle: #bundle))
        .connectionStatus(session)
    }
}

/// The full grid of liked artists.
struct LikedArtistsScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var part: LibraryPart<HomeShelf>

    /// Creates the screen and its part.
    init(session: SessionModel) {
        self.session = session
        _part = State(initialValue: LibraryPart<HomeShelf>(
            stream: { [library = session.library] in
                library.page(HomeShelf.self, key: .home(.likedArtists))
            },
            refresh: { [sync = session.sync] in
                await sync.refresh(.home(.likedArtists))
            }
        ))
    }

    /// The grid, or the empty state.
    var body: some View {
        PartView(session: session, part: part) { shelf in
            let artists = shelf.items.compactMap { item -> Artist? in
                if case .artist(let artist) = item { return artist }
                return nil
            }
            if artists.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Artists Yet", bundle: #bundle)
                    } icon: {
                        Image(systemName: "music.mic")
                    }
                } description: {
                    Text(
                        "Use the heart on a song, album or artist to keep it here.",
                        bundle: #bundle
                    )
                }
            } else {
                ArtistGrid(session: session, artists: artists, showsLibraryMark: false)
            }
        }
        .navigationTitle(Text("Liked Artists", bundle: #bundle))
        .connectionStatus(session)
    }
}

/// A two-column grid of album cards, wrapped in its own vertical scroll view.
struct AlbumGrid: View {
    /// The signed-in session.
    let session: SessionModel
    /// The albums, in grid order.
    let albums: [Album]
    /// Whether albums in the library show the check mark on their covers.
    var showsLibraryMark = false
    /// The subtitle under each card before the edition labels apply.
    var subtitle: (Album) -> String = { $0.artistLine }

    /// The scrollable grid.
    var body: some View {
        ScrollView {
            AlbumGridCells(
                session: session,
                albums: albums,
                showsLibraryMark: showsLibraryMark,
                subtitle: subtitle
            )
            .padding(.horizontal)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
    }
}

/// The two-column grid of album cards without a scroll view, for grids that
/// sit inside a list section.
struct AlbumGridCells: View {
    /// The signed-in session.
    let session: SessionModel
    /// The albums, in grid order.
    let albums: [Album]
    /// Whether albums in the library show the check mark on their covers.
    var showsLibraryMark = false
    /// The subtitle under each card before the edition labels apply.
    var subtitle: (Album) -> String = { $0.artistLine }

    /// The grid cells.
    var body: some View {
        let labels = AlbumLabels(albums, subtitle: subtitle)
        let columns = [
            GridItem(.flexible(), spacing: 16, alignment: .top),
            GridItem(.flexible(), spacing: 16, alignment: .top),
        ]
        LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
            ForEach(albums) { album in
                NavigationLink(value: Route.album(album.id)) {
                    AlbumCard(
                        album: album,
                        title: labels.titles[album.id] ?? album.title,
                        subtitle: labels.subtitles[album.id] ?? subtitle(album),
                        loader: session.artwork,
                        width: nil,
                        showsLibraryMark: showsLibraryMark
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// A three-column grid of artist cards.
struct ArtistGrid: View {
    /// The signed-in session.
    let session: SessionModel
    /// The artists, in grid order.
    let artists: [Artist]
    /// Whether artists in the library show the check mark on their portraits.
    var showsLibraryMark = false

    /// The scrollable grid.
    var body: some View {
        let columns = [
            GridItem(.flexible(), spacing: 12, alignment: .top),
            GridItem(.flexible(), spacing: 12, alignment: .top),
            GridItem(.flexible(), spacing: 12, alignment: .top),
        ]
        ScrollView {
            LazyVGrid(columns: columns, alignment: .center, spacing: 16) {
                ForEach(artists) { artist in
                    NavigationLink(value: Route.artist(artist.id)) {
                        ArtistCard(
                            artist: artist,
                            loader: session.artwork,
                            width: nil,
                            showsLibraryMark: showsLibraryMark
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
    }
}

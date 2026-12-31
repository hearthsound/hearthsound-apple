// SPDX-License-Identifier: MPL-2.0
// HomeListScreen: one Home section's full list: albums, songs, playlists or recent items.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// One Home section's full list, opened from a shelf title.
struct HomeListScreen: View {
    /// The signed-in session.
    let session: SessionModel
    /// The section whose list is shown.
    let section: HomeSection

    /// The list of the section's shape.
    @ViewBuilder
    var body: some View {
        switch section {
        case .recentlyPlayed:
            RecentList(session: session)
        case .recommendedAlbums, .recentlyAdded, .becauseYouListen, .mostPlayed,
             .highestRated, .randomAlbums:
            HomeAlbumList(session: session, section: section)
        case .recommendedStations:
            HomeStationList(session: session)
        case .generatedPlaylists:
            GeneratedPlaylistsList(session: session)
        case .likedSongs:
            HomeSongList(session: session, collection: .liked, title: HomeText.title(.likedSongs))
        case .randomSongs:
            HomeSongList(session: session, collection: .random, title: HomeText.title(.randomSongs))
        case .likedAlbums:
            LikedAlbumsScreen(session: session)
        case .likedArtists:
            LikedArtistsScreen(session: session)
        }
    }
}

/// The full grid of a Home album section.
private struct HomeAlbumList: View {
    let session: SessionModel
    let section: HomeSection
    @State private var part: LibraryPart<HomeShelf>

    /// Creates the list and its part.
    init(session: SessionModel, section: HomeSection) {
        self.session = session
        self.section = section
        _part = State(initialValue: LibraryPart<HomeShelf>(
            refreshOnEveryAppear: section != .randomAlbums,
            stream: { [library = session.library] in
                library.page(HomeShelf.self, key: .homeList(section))
            },
            refresh: { [sync = session.sync] in
                await sync.refresh(.homeList(section))
            }
        ))
    }

    /// The grid, or the empty state.
    var body: some View {
        PartView(session: session, part: part, followsChanges: section != .randomAlbums) { shelf in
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
                    Text("Albums with songs in your library show up here.", bundle: #bundle)
                }
            } else {
                AlbumGrid(session: session, albums: albums, showsLibraryMark: false)
            }
        }
        .navigationTitle(Text(verbatim: title))
        .navigationBarTitleDisplayMode(.inline)
        .connectionStatus(session)
    }

    /// The list title, with the seed artist when the shelf names one.
    private var title: String {
        var seed: String?
        if case .content(let shelf) = part.phase {
            seed = shelf.seedName
        }
        return HomeText.title(section, seedName: seed)
    }
}

/// The full list of the recently played items.
private struct RecentList: View {
    let session: SessionModel
    @State private var part: LibraryPart<[RecentItem]>

    /// Creates the list and its part.
    init(session: SessionModel) {
        self.session = session
        _part = State(initialValue: LibraryPart<[RecentItem]>(
            stream: { [library = session.library] in library.recentItems() },
            refresh: { [sync = session.sync] in await sync.refresh(.recent) }
        ))
    }

    /// The list, or the empty state.
    var body: some View {
        PartView(session: session, part: part) { items in
            if items.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("Nothing Played Yet", bundle: #bundle)
                    } icon: {
                        Image(systemName: "clock")
                    }
                }
            } else {
                List {
                    Section {
                        ForEach(items) { item in
                            if item.kind == .station, let station = item.station {
                                StationRow(session: session, station: station)
                            } else {
                                NavigationLink(value: route(for: item)) {
                                    HStack(spacing: 12) {
                                        artwork(for: item)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title)
                                                .lineLimit(1)
                                            Text(verbatim: subtitle(for: item))
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .listSectionSeparator(.hidden)
                }
                .listStyle(.plain)
                .pageBottomSpace(endsWithListRow: true)
            }
        }
        .navigationTitle(Text(verbatim: HomeText.title(.recentlyPlayed)))
        .navigationBarTitleDisplayMode(.inline)
        .connectionStatus(session)
    }

    /// The cover of one recent item.
    @ViewBuilder
    private func artwork(for item: RecentItem) -> some View {
        switch item.kind {
        case .album:
            ArtworkView(
                id: item.itemID,
                symbol: "square.stack",
                loader: session.artwork,
                pixelSize: 300,
                side: 44
            )
        case .artist:
            ArtworkView(
                id: item.itemID,
                symbol: "music.mic",
                loader: session.artwork,
                pixelSize: 300,
                side: 44,
                isCircle: true
            )
        case .playlist, .station:
            MosaicView(
                covers: item.covers,
                loader: session.artwork,
                pixelSize: 300,
                side: 44
            )
        }
    }

    /// The second line of one recent item.
    private func subtitle(for item: RecentItem) -> String {
        if item.kind == .playlist, let count = item.songCount {
            return String(localized: "\(count) songs", bundle: #bundle)
        }
        return item.subtitle
    }

    /// The page one recent item opens.
    private func route(for item: RecentItem) -> Route {
        switch item.kind {
        case .album:
            return .album(item.itemID)
        case .artist:
            return .artist(item.itemID)
        case .playlist:
            return .playlist(item.itemID)
        case .station:
            return .homeList(.recentlyPlayed)
        }
    }
}

/// The full grid of Recommended Stations, the same shelf Home shows.
private struct HomeStationList: View {
    let session: SessionModel
    @State private var part: LibraryPart<HomeShelf>

    /// Creates the list and its part, reading the shelf Home shows.
    init(session: SessionModel) {
        self.session = session
        _part = State(initialValue: LibraryPart<HomeShelf>(
            stream: { [library = session.library] in
                library.page(HomeShelf.self, key: .home(.recommendedStations))
            },
            refresh: { [sync = session.sync] in
                await sync.refresh(.home(.recommendedStations))
            }
        ))
    }

    /// The grid, or the empty state.
    var body: some View {
        PartView(session: session, part: part) { shelf in
            let stations = shelf.items.compactMap { item -> Station? in
                if case .station(let station) = item { return station }
                return nil
            }
            if stations.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Stations Yet", bundle: #bundle)
                    } icon: {
                        Image(systemName: "dot.radiowaves.left.and.right")
                    }
                } description: {
                    Text("Stations built from what you listen to show up here.", bundle: #bundle)
                }
            } else {
                stationGrid(stations)
            }
        }
        .navigationTitle(Text(verbatim: HomeText.title(.recommendedStations)))
        .navigationBarTitleDisplayMode(.inline)
        .connectionStatus(session)
    }

    /// The two-column grid of station cards.
    ///
    /// - Parameter stations: The stations.
    /// - Returns: The grid.
    private func stationGrid(_ stations: [Station]) -> some View {
        let columns = [
            GridItem(.flexible(), spacing: 16, alignment: .top),
            GridItem(.flexible(), spacing: 16, alignment: .top),
        ]
        return ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(stations) { station in
                    StationCard(session: session, station: station, width: nil)
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
        }
        .pageBottomSpace()
    }
}

/// The full list of generated playlists.
private struct GeneratedPlaylistsList: View {
    let session: SessionModel
    @State private var part: LibraryPart<[Playlist]>

    /// Creates the list and its part.
    init(session: SessionModel) {
        self.session = session
        _part = State(initialValue: LibraryPart<[Playlist]>(
            stream: { [library = session.library] in
                LibraryStreams.map(library.playlists()) { list in
                    list.map { items in items.filter { $0.generatedBy != nil } }
                }
            },
            refresh: { [sync = session.sync] in await sync.refresh(.playlists) }
        ))
    }

    /// The list, or the empty state.
    var body: some View {
        PartView(session: session, part: part) { playlists in
            if playlists.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Playlists Yet", bundle: #bundle)
                    } icon: {
                        Image(systemName: "music.note.list")
                    }
                }
            } else {
                List {
                    Section {
                        ForEach(playlists) { playlist in
                            NavigationLink(value: Route.playlist(playlist.id)) {
                                HStack(spacing: 12) {
                                    MosaicView(
                                        covers: playlist.covers,
                                        loader: session.artwork,
                                        pixelSize: 300,
                                        side: 56
                                    )
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(playlist.name)
                                            .lineLimit(1)
                                        Text(verbatim: countText(playlist.songCount))
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }
                    }
                    .listSectionSeparator(.hidden)
                }
                .listStyle(.plain)
                .pageBottomSpace(endsWithListRow: true)
            }
        }
        .navigationTitle(Text(verbatim: HomeText.title(.generatedPlaylists)))
        .navigationBarTitleDisplayMode(.inline)
        .connectionStatus(session)
    }

    /// The song count text.
    private func countText(_ count: Int) -> String {
        String(localized: "\(count) songs", bundle: #bundle)
    }
}

/// The full list of a Home song section.
private struct HomeSongList: View {
    let session: SessionModel
    let collection: SongCollection
    let title: String
    @State private var part: LibraryPart<SongList>

    /// Creates the list and its part.
    init(session: SessionModel, collection: SongCollection, title: String) {
        self.session = session
        self.collection = collection
        self.title = title
        let drawsAtRandom: Bool
        if case .random = collection {
            drawsAtRandom = true
        } else {
            drawsAtRandom = false
        }
        _part = State(initialValue: LibraryPart<SongList>(
            refreshOnEveryAppear: !drawsAtRandom,
            stream: { [library = session.library] in library.songList(in: collection) },
            refresh: { [sync = session.sync] in await sync.refresh(.songs(collection)) }
        ))
    }

    /// Whether the list draws a new random result on every refresh.
    private var drawsAtRandom: Bool {
        if case .random = collection {
            return true
        }
        return false
    }

    /// The list, or the empty state.
    var body: some View {
        PartView(session: session, part: part, followsChanges: !drawsAtRandom) { list in
            if list.songs.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Songs Yet", bundle: #bundle)
                    } icon: {
                        Image(systemName: "music.note")
                    }
                }
            } else {
                List {
                    ForEach(list.sections) { section in
                        Section {
                            ForEach(section.entries) { entry in
                                SongRow(song: entry.song, session: session) {
                                    session.playback.play(
                                        list.songs,
                                        startingAt: entry.index,
                                        shuffled: nil,
                                        source: .track(entry.song.id)
                                    )
                                }
                            }
                        } header: {
                            if let header = section.title {
                                Text(verbatim: header)
                            }
                        }
                        .listSectionSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .pageBottomSpace(endsWithListRow: true)
            }
        }
        .navigationTitle(Text(verbatim: title))
        .navigationBarTitleDisplayMode(.inline)
        .connectionStatus(session)
    }
}

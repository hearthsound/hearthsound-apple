// SPDX-License-Identifier: MPL-2.0
// AlbumsScreen: the library's albums in a two-column grid, with sort and genre menus.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The library's Albums screen: a two-column grid with a sort menu and a
/// genre submenu.
struct AlbumsScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var order: AlbumSort = .name
    @State private var genre: String?
    @State private var genres: [Genre] = []

    /// The screen content.
    var body: some View {
        AlbumsOrderView(session: session, order: combinedOrder)
            .id(combinedOrder)
            .navigationTitle(Text("Albums", bundle: #bundle))
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    sortMenu
                }
            }
            .connectionStatus(session)
            .task {
                await followGenres()
            }
    }

    /// The sort, or the genre when one is chosen.
    private var combinedOrder: AlbumOrder {
        if let genre {
            return .genre(genre)
        }
        return .sorted(order)
    }

    /// The sort menu with the orders and the genre submenu when genres exist.
    private var sortMenu: some View {
        Menu {
            Picker(selection: sortBinding) {
                ForEach(AlbumSort.allCases, id: \.self) { sort in
                    Text(SortText.album(sort)).tag(sort.rawValue)
                }
            } label: {
                Text("Sort", bundle: #bundle)
            }
            if !genres.isEmpty {
                Menu {
                    Picker(selection: genreBinding) {
                        Text("All Genres", bundle: #bundle).tag("")
                        ForEach(genres, id: \.name) { item in
                            Text(item.name.localizedCapitalized).tag(item.name)
                        }
                    } label: {
                        Text("Genre", bundle: #bundle)
                    }
                } label: {
                    Label {
                        Text("Genre", bundle: #bundle)
                    } icon: {
                        Image(systemName: "music.note.list")
                    }
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .accessibilityLabel(Text("Sort", bundle: #bundle))
    }

    /// The sort picker's selection; a chosen genre keeps A-Z selected.
    private var sortBinding: Binding<String> {
        Binding(
            get: { order.rawValue },
            set: { value in
                guard let sort = AlbumSort(rawValue: value) else { return }
                genre = nil
                order = sort
            }
        )
    }

    /// The genre picker's selection; picking All Genres returns to A-Z.
    private var genreBinding: Binding<String> {
        Binding(
            get: { genre ?? "" },
            set: { value in
                if value.isEmpty {
                    genre = nil
                    order = .name
                } else {
                    order = .name
                    genre = value
                }
            }
        )
    }

    /// Observes the stored genre list and refreshes it once.
    private func followGenres() async {
        async let refreshed: HSError? = session.sync.refresh(.genres)
        for await list in session.library.page([Genre].self, key: .genres) {
            genres = list ?? []
        }
        _ = await refreshed
    }
}

/// The album grid of one order.
private struct AlbumsOrderView: View {
    let session: SessionModel
    let order: AlbumOrder
    @State private var part: LibraryPart<[Album]>

    /// Creates the grid view and its part.
    init(session: SessionModel, order: AlbumOrder) {
        self.session = session
        self.order = order
        let stream: @MainActor () -> AsyncStream<[Album]?>
        if order == .sorted(.name) {
            stream = { [library = session.library] in library.albums() }
        } else {
            stream = { [library = session.library] in
                library.page([Album].self, key: .albums(order))
            }
        }
        _part = State(initialValue: LibraryPart<[Album]>(
            stream: stream,
            refresh: { [sync = session.sync] in
                await sync.refresh(.albumList(order))
            }
        ))
    }

    /// The grid, or the empty state.
    var body: some View {
        PartView(
            session: session,
            part: part,
            followsChanges: order != .sorted(.random)
        ) { albums in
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
                grid(albums)
            }
        }
    }

    /// The two-column grid of album cards.
    private func grid(_ albums: [Album]) -> some View {
        let labels = AlbumLabels(albums)
        let columns = [
            GridItem(.flexible(), spacing: 16, alignment: .top),
            GridItem(.flexible(), spacing: 16, alignment: .top),
        ]
        return ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(albums) { album in
                    CardLink(to: Route.album(album.id)) {
                        AlbumCard(
                            album: album,
                            title: labels.titles[album.id] ?? album.title,
                            subtitle: labels.subtitles[album.id] ?? album.artistLine,
                            loader: session.artwork,
                            width: nil,
                            showsLibraryMark: false
                        )
                    }
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
    }
}

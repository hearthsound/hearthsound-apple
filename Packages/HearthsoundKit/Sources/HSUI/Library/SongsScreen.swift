// SPDX-License-Identifier: MPL-2.0
// SongsScreen: every song in the library, sectioned by letter, with sort and genre menus.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// The library's Songs screen: the whole library in the chosen order, with
/// Play, Shuffle, a sort menu and a genre submenu.
struct SongsScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var order: SongOrder = .sorted(.title)
    @State private var genres: [Genre] = []

    /// The screen content.
    var body: some View {
        SongsOrderView(session: session, order: order)
            .id(order)
            .navigationTitle(Text("Songs", bundle: #bundle))
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    sortMenu
                }
            }
            .sessionChrome(session)
            .connectionStatus(session)
            .task {
                await followGenres()
            }
    }

    /// The sort menu with the six orders and the genre submenu when genres exist.
    private var sortMenu: some View {
        Menu {
            Picker(selection: sortBinding) {
                ForEach(SongSort.allCases, id: \.self) { sort in
                    Text(SortText.song(sort)).tag(sort.rawValue)
                }
            } label: {
                Text("Sort", bundle: #bundle)
            }
            if !genres.isEmpty {
                Menu {
                    Picker(selection: genreBinding) {
                        Text("All Genres", bundle: #bundle).tag("")
                        ForEach(genres, id: \.name) { genre in
                            Text(genre.name.localizedCapitalized).tag(genre.name)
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

    /// The sort picker's selection: the chosen sort, or A-Z while a genre is chosen.
    private var sortBinding: Binding<String> {
        Binding(
            get: {
                if case .sorted(let sort) = order {
                    return sort.rawValue
                }
                return SongSort.title.rawValue
            },
            set: { value in
                guard let sort = SongSort(rawValue: value) else { return }
                order = .sorted(sort)
            }
        )
    }

    /// The genre picker's selection: the chosen genre, or empty for none.
    private var genreBinding: Binding<String> {
        Binding(
            get: {
                if case .genre(let name) = order {
                    return name
                }
                return ""
            },
            set: { value in
                order = value.isEmpty ? .sorted(.title) : .genre(value)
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

/// The song list of one order: rebuilds its part when the order changes.
private struct SongsOrderView: View {
    let session: SessionModel
    let order: SongOrder
    @State private var part: LibraryPart<SongList>

    /// Creates the order view and its part.
    init(session: SessionModel, order: SongOrder) {
        self.session = session
        self.order = order
        let collection = SongCollection.library(order)
        _part = State(initialValue: LibraryPart<SongList>(
            stream: { [library = session.library] in
                library.songList(in: collection)
            },
            refresh: { [sync = session.sync] in
                await sync.refresh(.songs(collection))
            }
        ))
    }

    /// The part view, or the empty state when the library has no songs.
    var body: some View {
        PartView(session: session, part: part) { list in
            if list.songs.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Songs Yet", bundle: #bundle)
                    } icon: {
                        Image(systemName: "music.note")
                    }
                } description: {
                    Text(
                        "Songs you like, save or add to a playlist show up here.",
                        bundle: #bundle
                    )
                }
            } else {
                songsList(list)
            }
        }
    }

    /// The sectioned list with Play and Shuffle in the first row.
    private func songsList(_ list: SongList) -> some View {
        let playable = list.songs.contains { session.canPlayNow($0) }
        return List {
            Section {
                HStack(spacing: 12) {
                    AccentButton(Text("Play", bundle: #bundle), systemImage: "play.fill") {
                        Task { _ = await session.play(.library(order), shuffled: false) }
                    }
                    Button {
                        Task { _ = await session.play(.library(order), shuffled: true) }
                    } label: {
                        BorderedButtonLabel(title: Text("Shuffle", bundle: #bundle), systemImage: "shuffle")
                    }
                    .buttonStyle(.bordered)
                }
                .labelStyle(.titleAndIcon)
                .labelIconToTitleSpacing(8)
                .controlSize(.large)
                .disabled(!playable)
                .listRowSeparator(.hidden)
            }
            .listSectionSeparator(.hidden)
            ForEach(list.sections) { section in
                Section {
                    ForEach(section.entries) { entry in
                        SongRow(song: entry.song, session: session) {
                            session.playback.play(
                                list.songs,
                                startingAt: entry.index,
                                shuffled: false,
                                source: .track(entry.song.id)
                            )
                        }
                    }
                } header: {
                    if let title = section.title {
                        Text(verbatim: title)
                    }
                }
                .sectionIndexLabel(section.indexTitle)
                .listSectionSeparator(.hidden)
            }
        }
        .listSectionSpacing(0)
        .listStyle(.plain)
        .pageBottomSpace(endsWithListRow: true)
    }
}

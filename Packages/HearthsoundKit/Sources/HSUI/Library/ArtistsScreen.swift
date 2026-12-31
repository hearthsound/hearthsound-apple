// SPDX-License-Identifier: MPL-2.0
// ArtistsScreen: the library's artists with portraits, sections and three orders.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The library's Artists screen: round portraits in sections by index letter
/// for A-Z, and an unsectioned list for the other orders.
struct ArtistsScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var sort: ArtistSort = .name

    /// The screen content.
    var body: some View {
        ArtistsOrderView(session: session, sort: sort)
            .id(sort)
            .navigationTitle(Text("Artists", bundle: #bundle))
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    sortMenu
                }
            }
            .connectionStatus(session)
    }

    /// The sort menu.
    private var sortMenu: some View {
        Menu {
            Picker(selection: sortBinding) {
                ForEach(ArtistSort.allCases, id: \.self) { value in
                    Text(SortText.artist(value)).tag(value.rawValue)
                }
            } label: {
                Text("Sort", bundle: #bundle)
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .accessibilityLabel(Text("Sort", bundle: #bundle))
    }

    /// The sort picker's binding.
    private var sortBinding: Binding<String> {
        Binding(
            get: { sort.rawValue },
            set: { value in
                guard let selected = ArtistSort(rawValue: value) else { return }
                sort = selected
            }
        )
    }
}

/// The artist list of one order.
private struct ArtistsOrderView: View {
    let session: SessionModel
    let sort: ArtistSort
    @State private var part: LibraryPart<[Artist]>

    /// Creates the list view and its part.
    init(session: SessionModel, sort: ArtistSort) {
        self.session = session
        self.sort = sort
        let stream: @MainActor () -> AsyncStream<[Artist]?>
        if sort == .name {
            stream = { [library = session.library] in library.artists() }
        } else {
            stream = { [library = session.library] in
                library.page([Artist].self, key: .artists(sort))
            }
        }
        _part = State(initialValue: LibraryPart<[Artist]>(
            stream: stream,
            refresh: { [sync = session.sync] in
                await sync.refresh(.artistList(sort))
            }
        ))
    }

    /// The list, or the empty state.
    var body: some View {
        PartView(session: session, part: part) { artists in
            if artists.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Artists Yet", bundle: #bundle)
                    } icon: {
                        Image(systemName: "music.mic")
                    }
                } description: {
                    Text("Artists with songs in your library show up here.", bundle: #bundle)
                }
            } else if sort == .name {
                sectionedList(artists)
            } else {
                plainList(artists)
            }
        }
    }

    /// The A-Z list, one section per index letter.
    private func sectionedList(_ artists: [Artist]) -> some View {
        let sections = ArtistSections(artists)
        return List {
            ForEach(sections.groups, id: \.title) { group in
                Section {
                    ForEach(group.artists) { artist in
                        row(artist)
                    }
                } header: {
                    Text(verbatim: group.title)
                }
                .sectionIndexLabel(group.title)
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .pageBottomSpace(endsWithListRow: true)
    }

    /// The list of another order, without sections.
    private func plainList(_ artists: [Artist]) -> some View {
        List {
            Section {
                ForEach(artists) { artist in
                    row(artist)
                }
            }
            .listSectionSeparator(.hidden)
        }
        .listStyle(.plain)
        .pageBottomSpace(endsWithListRow: true)
    }

    /// One artist row with a round portrait.
    private func row(_ artist: Artist) -> some View {
        NavigationLink(value: Route.artist(artist.id)) {
            HStack(spacing: 12) {
                ArtworkView(
                    id: artist.id,
                    symbol: "music.mic",
                    loader: session.artwork,
                    pixelSize: 300,
                    side: 44,
                    isCircle: true
                )
                Text(artist.name)
                    .lineLimit(1)
            }
        }
    }
}

/// The index groups of an A-Z artist list, in list order.
private struct ArtistSections {
    /// One group of artists under an index letter.
    struct Group {
        /// The index letter.
        let title: String
        /// The artists under the letter.
        var artists: [Artist]
    }

    /// The groups, in the order the server put them.
    let groups: [Group]

    /// Groups consecutive artists that share an index letter.
    init(_ artists: [Artist]) {
        var groups: [Group] = []
        for artist in artists {
            if let last = groups.last, last.title == artist.indexTitle {
                groups[groups.count - 1].artists.append(artist)
            } else {
                groups.append(Group(title: artist.indexTitle, artists: [artist]))
            }
        }
        self.groups = groups
    }
}

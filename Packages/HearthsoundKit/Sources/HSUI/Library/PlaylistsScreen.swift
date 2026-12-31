// SPDX-License-Identifier: MPL-2.0
// PlaylistsScreen: the library's playlists with a cover mosaic and song count.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The library's Playlists screen: one row per playlist.
struct PlaylistsScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @Environment(Router.self) private var router
    @State private var part: LibraryPart<[Playlist]>
    @State private var showNewForm = false

    /// Creates the screen and its part.
    init(session: SessionModel) {
        self.session = session
        _part = State(initialValue: LibraryPart<[Playlist]>(
            stream: { [library = session.library] in library.playlists() },
            refresh: { [sync = session.sync] in
                await sync.refresh(.playlists)
            }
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
                } description: {
                    Text("Playlists you create show up here.", bundle: #bundle)
                } actions: {
                    Button {
                        showNewForm = true
                    } label: {
                        Text("New Playlist", bundle: #bundle)
                    }
                    .accessibilityIdentifier("playlists.newEmpty")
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
                                        Text(verbatim: subtitleText(playlist))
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
        .navigationTitle(Text("Playlists", bundle: #bundle))
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showNewForm = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(Text("New Playlist", bundle: #bundle))
                .accessibilityIdentifier("playlists.new")
            }
        }
        .sheet(isPresented: $showNewForm) {
            NewPlaylistForm(session: session) { playlist in
                router.open(.playlist(playlist.id))
            }
        }
        .connectionStatus(session)
    }

    /// The second line of one playlist row: the song count, or who owns a
    /// shared playlist of someone else.
    ///
    /// - Parameter playlist: The playlist.
    /// - Returns: The subtitle text.
    private func subtitleText(_ playlist: Playlist) -> String {
        if !playlist.owner.isEmpty, !session.owns(playlist) {
            let count = songCountText(playlist.songCount)
            return String(
                format: String(localized: "By %@ - %@", bundle: #bundle),
                playlist.owner,
                count
            )
        }
        return songCountText(playlist.songCount)
    }

    /// The song count text.
    private func songCountText(_ count: Int) -> String {
        String(localized: "\(count) songs", bundle: #bundle)
    }
}

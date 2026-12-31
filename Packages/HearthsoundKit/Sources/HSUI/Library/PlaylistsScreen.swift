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

    @State private var part: LibraryPart<[Playlist]>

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
                                        Text(verbatim: songCountText(playlist.songCount))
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
        .connectionStatus(session)
    }

    /// The song count text.
    private func songCountText(_ count: Int) -> String {
        String(localized: "\(count) songs", bundle: #bundle)
    }
}

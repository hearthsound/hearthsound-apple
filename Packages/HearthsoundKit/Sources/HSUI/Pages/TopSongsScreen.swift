// SPDX-License-Identifier: MPL-2.0
// TopSongsScreen: an artist's most played songs, up to one hundred.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// An artist's full top songs list.
struct TopSongsScreen: View {
    /// The signed-in session.
    let session: SessionModel
    /// The artist's client id.
    let artistID: String
    /// The artist's name, for the title.
    let name: String

    @State private var part: LibraryPart<[Song]>

    /// Creates the screen and its part.
    init(session: SessionModel, artistID: String, name: String) {
        self.session = session
        self.artistID = artistID
        self.name = name
        _part = State(initialValue: LibraryPart<[Song]>(
            stream: { [library = session.library] in
                library.songStream(in: .artistTop(artistID))
            },
            refresh: { [sync = session.sync] in
                await sync.refresh(.songs(.artistTop(artistID)))
            }
        ))
    }

    /// The list, or the empty state.
    var body: some View {
        PartView(session: session, part: part) { songs in
            if songs.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Songs Yet", bundle: #bundle)
                    } icon: {
                        Image(systemName: "music.note")
                    }
                }
            } else {
                List {
                    Section {
                        ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                            SongRow(
                                song: song,
                                session: session,
                                detail: .album,
                                showsLibraryMark: true
                            ) {
                                session.playback.play(
                                    songs,
                                    startingAt: index,
                                    shuffled: nil,
                                    source: .track(song.id)
                                )
                            }
                        }
                    }
                    .listSectionSeparator(.hidden)
                }
                .listStyle(.plain)
                .pageBottomSpace(endsWithListRow: true)
            }
        }
        .navigationTitle(Text(verbatim: titleText))
        .navigationBarTitleDisplayMode(.inline)
        .connectionStatus(session)
    }

    /// The screen title: "Top Songs by <name>", or "Top Songs" without a name.
    private var titleText: String {
        if name.isEmpty {
            return String(localized: "Top Songs", bundle: #bundle)
        }
        return String(
            format: String(localized: "Top Songs by %@", bundle: #bundle),
            name
        )
    }
}

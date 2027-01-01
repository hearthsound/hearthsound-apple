// SPDX-License-Identifier: MPL-2.0
// GenresScreen: every genre in the library as cards that start a station.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The All Genres screen: every genre the server holds, alphabetically.
struct GenresScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var part: LibraryPart<[Genre]>

    /// Creates the screen and its part.
    init(session: SessionModel) {
        self.session = session
        _part = State(initialValue: LibraryPart<[Genre]>(
            stream: { [library = session.library] in
                library.page([Genre].self, key: .genres)
            },
            refresh: { [sync = session.sync] in
                await sync.refresh(.genres)
            }
        ))
    }

    /// The grid, or the empty state.
    var body: some View {
        PartView(session: session, part: part) { genres in
            if genres.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Genres Yet", bundle: #bundle)
                    } icon: {
                        Image(systemName: "square.grid.2x2")
                    }
                } description: {
                    Text("Genres of the songs in your library show up here.", bundle: #bundle)
                }
            } else {
                ScrollView {
                    GenreGrid(session: session, cards: cards(genres))
                        .padding(.top, 8)
                }
                .pageBottomSpace()
            }
        }
        .navigationTitle(Text("All Genres", bundle: #bundle))
        .navigationBarTitleDisplayMode(.large)
        .connectionStatus(session)
    }

    /// The genre cards in alphabetical order of their titles.
    ///
    /// - Parameter genres: The server genres.
    /// - Returns: The cards to show.
    private func cards(_ genres: [Genre]) -> [TopGenre] {
        genres
            .map { TopGenre(title: GenreCatalog.title(for: $0.name), genre: $0) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

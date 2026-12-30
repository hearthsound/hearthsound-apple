// SPDX-License-Identifier: MPL-2.0
// SearchScreen: the search tab with Top Result, songs, albums and artists.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import SwiftUI

/// The search tab: a search field over results across songs, albums and artists.
struct SearchScreen: View {
    /// The signed-in session.
    let session: SessionModel

    /// The search screen.
    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(Text("Search", bundle: #bundle))
            .searchable(
                text: queryBinding,
                prompt: Text("Songs, Albums and Artists", bundle: #bundle)
            )
            .sessionChrome(session)
            .connectionStatus(session)
    }

    /// The search field's binding into the search model.
    private var queryBinding: Binding<String> {
        Binding(
            get: { session.search.query },
            set: { session.search.query = $0 }
        )
    }

    /// The trimmed query the full lists search for.
    private var trimmedQuery: String {
        session.search.query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The screen body for the current search state.
    @ViewBuilder
    private var content: some View {
        switch session.search.state {
        case .idle:
            ContentUnavailableView {
                Label {
                    Text("Search Your Music", bundle: #bundle)
                } icon: {
                    Image(systemName: "magnifyingglass")
                }
            } description: {
                Text("Find songs, albums and artists.", bundle: #bundle)
            }
        case .loading:
            ProgressView()
        case .results(let results):
            resultsList(results)
        case .empty:
            ContentUnavailableView {
                Label {
                    Text("No Results", bundle: #bundle)
                } icon: {
                    Image(systemName: "magnifyingglass")
                }
            }
        case .failed:
            ContentUnavailableView {
                Label {
                    Text("Could Not Search", bundle: #bundle)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                Text("The server did not answer. Try again in a moment.", bundle: #bundle)
            } actions: {
                Button {
                    retrySearch()
                } label: {
                    Text("Try Again", bundle: #bundle)
                }
            }
        }
    }

    /// The list of results: Top Result, songs, albums and artists.
    private func resultsList(_ results: SearchResults) -> some View {
        let query = trimmedQuery
        let albums = Array(results.albums.prefix(12))
        let artists = Array(results.artists.prefix(12))
        let labels = AlbumLabels(albums)
        return List {
            if let top = results.top {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        ShelfHeader(title: String(localized: "Top Result", bundle: #bundle))
                        TopResultCard(session: session, top: top)
                            .padding(.horizontal)
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                }
            }
            if !results.songs.isEmpty {
                Section {
                    ShelfHeader(
                        title: String(localized: "Songs", bundle: #bundle),
                        route: .search(.tracks, query)
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    ForEach(Array(results.songs.prefix(6).enumerated()), id: \.element.id) { _, song in
                        SongRow(song: song, session: session, showsLibraryMark: true) {
                            session.search.play(song)
                        }
                    }
                }
            }
            if !albums.isEmpty {
                Section {
                    Shelf(
                        title: String(localized: "Albums", bundle: #bundle),
                        route: .search(.albums, query)
                    ) {
                        ForEach(albums) { album in
                            NavigationLink(value: Route.album(album.id)) {
                                AlbumCard(
                                    album: album,
                                    title: labels.titles[album.id] ?? album.title,
                                    subtitle: labels.subtitles[album.id] ?? album.artistLine,
                                    loader: session.artwork,
                                    width: 160,
                                    showsLibraryMark: true
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                }
            }
            if !artists.isEmpty {
                Section {
                    Shelf(
                        title: String(localized: "Artists", bundle: #bundle),
                        route: .search(.artists, query)
                    ) {
                        ForEach(artists) { artist in
                            NavigationLink(value: Route.artist(artist.id)) {
                                ArtistCard(
                                    artist: artist,
                                    loader: session.artwork,
                                    width: 120,
                                    showsLibraryMark: true
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                }
            }
            if session.search.incomplete {
                Section {
                    HStack {
                        Text("Some music sources did not answer in time.", bundle: #bundle)
                        Spacer()
                        Button {
                            retrySearch()
                        } label: {
                            Text("Try Again", bundle: #bundle)
                        }
                    }
                    .listRowSeparator(.hidden)
                }
            }
        }
        .listSectionSpacing(12)
        .listStyle(.plain)
    }

    /// Restarts the search with the current query.
    private func retrySearch() {
        let text = session.search.query
        session.search.query = ""
        session.search.query = text
    }
}

/// The Top Result card: the entity with the highest search score.
private struct TopResultCard: View {
    let session: SessionModel
    let top: TopResult

    @Environment(Router.self) private var router

    /// The card for the top entity.
    var body: some View {
        switch top {
        case .artist(let artist):
            card(
                title: artist.name,
                subtitle: kindLine(String(localized: "Artist", bundle: #bundle), detail: nil),
                artwork: ArtworkView(
                    id: artist.id,
                    symbol: "music.mic",
                    loader: session.artwork,
                    pixelSize: 300,
                    side: 60,
                    isCircle: true
                ),
                action: {
                    router.open(.artist(artist.id))
                },
                play: {
                    _ = await session.play(.artist(artist.id), shuffled: false)
                }
            )
        case .album(let album):
            card(
                title: album.title,
                subtitle: kindLine(
                    String(localized: "Album", bundle: #bundle),
                    detail: album.artistLine
                ),
                artwork: ArtworkView(
                    id: album.id,
                    symbol: "square.stack",
                    loader: session.artwork,
                    pixelSize: 300,
                    side: 60
                ),
                action: {
                    router.open(.album(album.id))
                },
                play: {
                    _ = await session.play(.album(album.id), shuffled: false)
                }
            )
        case .song(let song):
            card(
                title: song.title,
                subtitle: kindLine(
                    String(localized: "Song", bundle: #bundle),
                    detail: song.artistLine
                ),
                artwork: ArtworkView(
                    id: song.hasImage ? song.artworkID : nil,
                    symbol: "music.note",
                    loader: session.artwork,
                    pixelSize: 300,
                    side: 60
                ),
                action: {
                    session.search.play(song)
                },
                play: nil
            )
        }
    }

    /// The muted line: the kind, then the artist when there is one.
    private func kindLine(_ kind: String, detail: String?) -> String {
        guard let detail, !detail.isEmpty else { return kind }
        return "\(kind) - \(detail)"
    }

    /// The card row: the tappable entity and, for artists and albums, a Play button.
    private func card<Artwork: View>(
        title: String,
        subtitle: String,
        artwork: Artwork,
        action: @escaping () -> Void,
        play: (@MainActor () async -> Void)?
    ) -> some View {
        HStack(spacing: 12) {
            Button(action: action) {
                HStack(spacing: 12) {
                    artwork
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title)
                            .font(.headline)
                            .lineLimit(1)
                        Text(verbatim: subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("search.top")
            if let play {
                Button {
                    Task { await play() }
                } label: {
                    Image(systemName: "play.fill")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(Text("Play", bundle: #bundle))
            }
        }
    }
}

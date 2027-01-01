// SPDX-License-Identifier: MPL-2.0
// SearchListScreen: one search kind's full list, loading more pages as it scrolls.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// One search kind's full list for a query.
struct SearchListScreen: View {
    /// The signed-in session.
    let session: SessionModel
    /// The kind the list shows.
    let kind: SearchKind
    /// The query text.
    let query: String

    @State private var model: SearchListModel

    /// Creates the list and its paging model.
    init(session: SessionModel, kind: SearchKind, query: String) {
        self.session = session
        self.kind = kind
        self.query = query
        _model = State(initialValue: session.searchList(kind: kind, query: query))
    }

    /// The screen body.
    var body: some View {
        Group {
            if model.isEmpty && model.failed {
                failureView
            } else if model.isEmpty && model.isComplete {
                emptyView
            } else if model.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                content
            }
        }
        .navigationTitle(Text(verbatim: title))
        .navigationBarTitleDisplayMode(.inline)
        .connectionStatus(session)
        .task {
            await model.loadNextIfNeeded()
        }
    }

    /// The list title.
    private var title: String {
        switch kind {
        case .tracks:
            return String(localized: "Songs", bundle: #bundle)
        case .albums:
            return String(localized: "Albums", bundle: #bundle)
        case .artists:
            return String(localized: "Artists", bundle: #bundle)
        }
    }

    /// The results of the current kind.
    @ViewBuilder
    private var content: some View {
        switch kind {
        case .tracks:
            songList
        case .albums:
            albumList
        case .artists:
            artistList
        }
    }

    /// The list of matching songs.
    private var songList: some View {
        List {
            Section {
                ForEach(Array(model.songs.enumerated()), id: \.element.id) { index, song in
                    SongRow(song: song, session: session, showsLibraryMark: true) {
                        play(song)
                    }
                    .listRowSeparator(index == model.songs.count - 1 ? .hidden : .automatic, edges: .bottom)
                    .task {
                        if index == model.songs.count - 1 {
                            await model.loadNextIfNeeded()
                        }
                    }
                }
            } footer: {
                pagingFooter
            }
            .listSectionSeparator(.hidden)
        }
        .listStyle(.plain)
        .pageBottomSpace(endsWithListRow: true)
    }

    /// The grid of matching albums.
    private var albumList: some View {
        let labels = AlbumLabels(model.albums)
        let columns = [
            GridItem(.flexible(), spacing: 16, alignment: .top),
            GridItem(.flexible(), spacing: 16, alignment: .top),
        ]
        return ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(Array(model.albums.enumerated()), id: \.element.id) { index, album in
                    AlbumCardLink(
                        session: session,
                        album: album,
                        title: labels.titles[album.id] ?? album.title,
                        subtitle: labels.subtitles[album.id] ?? album.artistLine,
                        width: nil,
                        showsLibraryMark: true
                    )
                    .task {
                        if index == model.albums.count - 1 {
                            await model.loadNextIfNeeded()
                        }
                    }
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
            pagingFooter
                .padding(.horizontal)
                .padding(.top, 12)
        }
        .pageBottomSpace()
    }

    /// The grid of matching artists.
    private var artistList: some View {
        let columns = [
            GridItem(.flexible(), spacing: 12, alignment: .top),
            GridItem(.flexible(), spacing: 12, alignment: .top),
            GridItem(.flexible(), spacing: 12, alignment: .top),
        ]
        return ScrollView {
            LazyVGrid(columns: columns, alignment: .center, spacing: 16) {
                ForEach(Array(model.artists.enumerated()), id: \.element.id) { index, artist in
                    ArtistCardLink(
                        session: session,
                        artist: artist,
                        width: nil,
                        showsLibraryMark: true
                    )
                    .task {
                        if index == model.artists.count - 1 {
                            await model.loadNextIfNeeded()
                        }
                    }
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
            pagingFooter
                .padding(.horizontal)
                .padding(.top, 12)
        }
        .pageBottomSpace()
    }

    /// The footer: a spinner while loading, Try Again after a failure, or the
    /// incomplete-source notice.
    @ViewBuilder
    private var pagingFooter: some View {
        if model.failed {
            Button {
                Task { await model.retry() }
            } label: {
                Text("Try Again", bundle: #bundle)
            }
        } else if model.isLoading {
            ProgressView()
                .frame(maxWidth: .infinity)
        } else if model.incompleteSources {
            Text("Some music sources did not answer in time.", bundle: #bundle)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    /// The view when the first page failed, or the offline view when the server cannot be reached.
    @ViewBuilder
    private var failureView: some View {
        if !session.isServerReachable {
            PartFailureView(session: session) {
                Task { await model.retry() }
            }
        } else {
            unreachableView
        }
    }

    /// The view when the first page failed while the server answers.
    private var unreachableView: some View {
        ContentUnavailableView {
            Label {
                Text("Could Not Load This Page", bundle: #bundle)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
        } description: {
            Text("The server did not answer. Try again in a moment.", bundle: #bundle)
        } actions: {
            Button {
                Task { await model.retry() }
            } label: {
                Text("Try Again", bundle: #bundle)
            }
        }
    }

    /// The view when nothing matched.
    private var emptyView: some View {
        ContentUnavailableView {
            Label {
                Text("No Results", bundle: #bundle)
            } icon: {
                Image(systemName: "magnifyingglass")
            }
        }
    }

    /// Plays one song of the list with all loaded songs as the queue.
    private func play(_ song: Song) {
        guard let index = model.songs.firstIndex(where: { $0.id == song.id }) else { return }
        session.playback.play(
            model.songs,
            startingAt: index,
            shuffled: nil,
            source: .track(song.id)
        )
    }
}

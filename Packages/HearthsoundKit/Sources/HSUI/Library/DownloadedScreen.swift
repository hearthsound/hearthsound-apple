// SPDX-License-Identifier: MPL-2.0
// DownloadedScreen: the playlists, albums and songs kept on the phone for playing without a connection.
import Foundation
import HSDesign
import HSModel
import HSPlayback
import HSScreens
import SwiftUI

/// The Downloaded screen: downloaded playlists, Liked Songs, albums and the songs row.
struct DownloadedScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var playlists: [Playlist] = []
    @State private var albumTitles: [String: String] = [:]

    /// The screen.
    var body: some View {
        let sources = session.downloads.sources
        Group {
            if sources.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Downloads", bundle: #bundle)
                    } icon: {
                        Image(systemName: "arrow.down.circle")
                    }
                } description: {
                    Text(
                        "Choose Download in the menu of a song, album or playlist to play it without a connection.",
                        bundle: #bundle
                    )
                }
            } else {
                list(sources)
            }
        }
        .navigationTitle(Text("Downloaded", bundle: #bundle))
        .navigationBarTitleDisplayMode(.large)
        .connectionStatus(session)
        .task {
            for await list in session.library.playlists() {
                if let list { playlists = list }
            }
        }
    }

    /// The list of downloaded sources.
    ///
    /// - Parameter sources: The wanted song ids of every source.
    /// - Returns: The list.
    private func list(_ sources: [DownloadSource: [String]]) -> some View {
        let playlistSources: [DownloadSource] = (sources[.liked] != nil ? [.liked] : [])
            + playlists.compactMap { playlist in sources[.playlist(playlist.id)] != nil ? .playlist(playlist.id) : nil }
            + sources.keys.filter { source in
                if case .playlist(let id) = source { return !playlists.contains { $0.id == id } }
                return false
            }.sorted { $0.key < $1.key }
        let albums: [String] = sources.keys.compactMap { source -> String? in
            if case .album(let id) = source { return id }
            return nil
        }.sorted { lhs, rhs in
            let left = albumTitles[lhs] ?? lhs
            let right = albumTitles[rhs] ?? rhs
            return left.localizedCaseInsensitiveCompare(right) == .orderedAscending
        }
        return List {
            if !playlistSources.isEmpty {
                Section {
                    ForEach(playlistSources, id: \.self) { source in
                        DownloadedSourceRow(
                            session: session,
                            source: source,
                            title: playlistTitle(source),
                            route: playlistRoute(source)
                        ) {
                            playlistCover(source)
                        }
                    }
                } header: {
                    Text("Playlists", bundle: #bundle)
                }
                .listSectionSeparator(.hidden)
            }
            if !albums.isEmpty {
                Section {
                    ForEach(albums, id: \.self) { albumID in
                        DownloadedAlbumRow(session: session, albumID: albumID, title: albumTitles[albumID])
                    }
                } header: {
                    Text("Albums", bundle: #bundle)
                }
                .listSectionSeparator(.hidden)
            }
            Section {
                NavigationLink(value: Route.downloadedSongs) {
                    HStack(spacing: 12) {
                        Image(systemName: "music.note")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                            .frame(width: 48, height: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Songs", bundle: #bundle)
                            Text(verbatim: songCount(Set(sources.values.flatMap { $0 }).count))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("downloaded.songs")
            }
            .listSectionSeparator(.hidden)
        }
        .listStyle(.plain)
        .pageBottomSpace(endsWithListRow: true)
        .task(id: albums) {
            albumTitles = session.library.albumTitles(ids: albums)
        }
    }

    /// The name of a playlist source.
    private func playlistTitle(_ source: DownloadSource) -> String {
        switch source {
        case .liked:
            return String(localized: "Liked Songs", bundle: #bundle)
        case .playlist(let id):
            return playlists.first { $0.id == id }?.name ?? String(localized: "Playlist", bundle: #bundle)
        default:
            return String(localized: "Playlist", bundle: #bundle)
        }
    }

    /// The route a playlist source opens.
    private func playlistRoute(_ source: DownloadSource) -> Route {
        if case .playlist(let id) = source {
            return .playlist(id)
        }
        return .liked
    }

    /// The cover of a playlist source.
    @ViewBuilder
    private func playlistCover(_ source: DownloadSource) -> some View {
        if case .playlist(let id) = source {
            MosaicView(
                covers: playlists.first { $0.id == id }?.covers ?? [],
                loader: session.artwork,
                pixelSize: 200,
                side: 48
            )
        } else {
            ArtworkView(
                id: nil,
                symbol: "heart.fill",
                loader: session.artwork,
                pixelSize: 200,
                side: 48
            )
        }
    }
}

/// The number of songs as a localized phrase.
///
/// - Parameter count: The song count.
/// - Returns: The formatted text.
func songCount(_ count: Int) -> String {
    String(format: String(localized: "%lld songs", bundle: #bundle), Int64(count))
}

/// One downloaded playlist, Liked Songs or album row with a status line and a menu.
private struct DownloadedSourceRow<Cover: View>: View {
    /// The signed-in session.
    let session: SessionModel
    /// The source the row shows.
    let source: DownloadSource
    /// The row's title.
    let title: String
    /// The route the row opens.
    let route: Route
    /// The cover view.
    let cover: () -> Cover

    /// The row.
    var body: some View {
        let summary = session.downloads.summary(of: source)
        HStack(spacing: 8) {
            NavigationLink(value: route) {
                HStack(spacing: 12) {
                    cover()
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title)
                            .lineLimit(1)
                        DownloadedStatusLine(summary: summary)
                    }
                    Spacer(minLength: 4)
                }
            }
            Menu {
                if summary.failed > 0 {
                    Button {
                        session.downloads.retry(source)
                    } label: {
                        Label {
                            Text("Try Again", bundle: #bundle)
                        } icon: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
                Button(role: .destructive) {
                    session.downloads.remove(source)
                } label: {
                    Label {
                        Text("Remove Download", bundle: #bundle)
                    } icon: {
                        Image(systemName: "trash")
                    }
                }
                .tint(.red)
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("More", bundle: #bundle))
        }
        .accessibilityIdentifier("downloaded.\(source.key)")
    }
}

/// One downloaded album row, reading its stored title when the screen does not know it yet.
private struct DownloadedAlbumRow: View {
    /// The signed-in session.
    let session: SessionModel
    /// The album's client id.
    let albumID: String
    /// The album's stored title, when the screen read it.
    let title: String?

    @State private var storedTitle: String?

    /// The row.
    var body: some View {
        DownloadedSourceRow(
            session: session,
            source: .album(albumID),
            title: title ?? storedTitle ?? String(localized: "Album", bundle: #bundle),
            route: .album(albumID)
        ) {
            ArtworkView(
                id: albumID,
                symbol: "square.stack",
                loader: session.artwork,
                pixelSize: 200,
                side: 48
            )
        }
        .task(id: albumID) {
            guard title == nil else { return }
            for await detail in session.library.page(AlbumDetail.self, key: .album(albumID)) {
                if let detail {
                    storedTitle = detail.title
                    break
                }
            }
        }
    }
}

/// The status line of one downloaded source.
private struct DownloadedStatusLine: View {
    /// The source's download summary.
    let summary: DownloadSummary

    /// The line.
    var body: some View {
        Group {
            if summary.total == 0 {
                Text(verbatim: songCount(0))
            } else if summary.failed > 0 {
                if summary.notOnServer == summary.failed {
                    Text(verbatim: String(
                        format: String(localized: "%lld songs are not on the server", bundle: #bundle),
                        Int64(summary.failed)
                    ))
                } else {
                    Text(verbatim: String(
                        format: String(localized: "%lld songs could not be downloaded", bundle: #bundle),
                        Int64(summary.failed)
                    ))
                }
            } else if summary.isComplete {
                Text(verbatim: songCount(summary.total))
            } else if summary.fraction != nil {
                HStack(spacing: 6) {
                    FetchProgressRing(percent: Int(((summary.fraction ?? 0) * 100).rounded()))
                    Text(verbatim: String(
                        format: String(localized: "%lld of %lld", bundle: #bundle),
                        Int64(summary.done),
                        Int64(summary.total)
                    ))
                }
            } else if let wait = summary.wait {
                Text(verbatim: wait.text)
            } else {
                HStack(spacing: 6) {
                    FetchProgressRing(percent: 0)
                    Text(verbatim: String(
                        format: String(localized: "%lld of %lld", bundle: #bundle),
                        Int64(summary.done),
                        Int64(summary.total)
                    ))
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

/// The downloaded songs: every wanted song once, by title, with Play and Shuffle.
struct DownloadedSongsScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var part: LibraryPart<SongList>

    /// Creates the screen and its part.
    init(session: SessionModel) {
        self.session = session
        _part = State(initialValue: LibraryPart<SongList>(
            stream: { [library = session.library] in
                library.songList(in: .downloaded)
            },
            refresh: { nil }
        ))
    }

    /// The screen.
    var body: some View {
        PartView(session: session, part: part) { list in
            if list.songs.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Downloads", bundle: #bundle)
                    } icon: {
                        Image(systemName: "arrow.down.circle")
                    }
                } description: {
                    Text(
                        "Choose Download in the menu of a song, album or playlist to play it without a connection.",
                        bundle: #bundle
                    )
                }
            } else {
                songsList(list)
            }
        }
        .navigationTitle(Text("Songs", bundle: #bundle))
        .navigationBarTitleDisplayMode(.large)
        .connectionStatus(session)
    }

    /// The sectioned list with Play and Shuffle in the first row.
    private func songsList(_ list: SongList) -> some View {
        let playable = list.songs.contains { session.canPlayNow($0) }
        return List {
            Section {
                HStack(spacing: 12) {
                    AccentButton(Text("Play", bundle: #bundle), systemImage: "play.fill") {
                        Task { _ = await session.play(.downloaded, shuffled: false) }
                    }
                    Button {
                        Task { _ = await session.play(.downloaded, shuffled: true) }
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

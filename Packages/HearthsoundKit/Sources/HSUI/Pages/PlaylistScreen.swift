// SPDX-License-Identifier: MPL-2.0
// PlaylistScreen: one playlist's page with its mosaic, songs and generated note.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// What the playlist page shows: the playlist and, once loaded, its songs.
struct PlaylistPage: Equatable, Sendable {
    /// The playlist row.
    var playlist: Playlist
    /// The songs, or nil while they are not stored yet.
    var songs: SongList?
}

/// One playlist's page.
struct PlaylistScreen: View {
    /// The signed-in session.
    let session: SessionModel
    /// The playlist's client id.
    let playlistID: String

    @State private var part: LibraryPart<PlaylistPage>

    /// Creates the page and its part.
    init(session: SessionModel, playlistID: String) {
        self.session = session
        self.playlistID = playlistID
        _part = State(initialValue: LibraryPart<PlaylistPage>(
            stream: { [library = session.library] in
                let playlists = library.playlists()
                let songs = library.songList(in: .playlist(playlistID))
                return LibraryStreams.combine(playlists, songs) { list, songList in
                    guard let playlist = list?.first(where: { $0.id == playlistID }) else {
                        return nil
                    }
                    return PlaylistPage(playlist: playlist, songs: songList)
                }
            },
            refresh: { [library = session.library, sync = session.sync] in
                let error = await sync.refresh(.playlists)
                if let error { return error }
                guard let stored = library.storedPlaylists(),
                      stored.contains(where: { $0.id == playlistID })
                else { return .notFound }
                return await sync.refresh(.songs(.playlist(playlistID)))
            }
        ))
    }

    /// The page.
    var body: some View {
        PartView(
            session: session,
            part: part,
            notFoundTitle: "Playlist Not Found",
            notFoundMessage: "It is not in your library."
        ) { page in
            PlaylistContent(session: session, page: page)
        }
        .navigationTitle(Text("Playlist", bundle: #bundle))
        .navigationBarTitleDisplayMode(.inline)
        .connectionStatus(session)
    }
}

/// One loaded playlist page.
private struct PlaylistContent: View {
    let session: SessionModel
    let page: PlaylistPage

    @State private var playError: HSError?

    /// The page content.
    var body: some View {
        let playlist = page.playlist
        let songs = page.songs?.songs ?? []
        List {
            Section {
                PageHeader(
                    title: playlist.name,
                    subtitle: detailsText(playlist),
                    note: generatedNote(playlist),
                    message: playFailureText(playError),
                    playable: !songs.isEmpty && songs.contains { session.isPlayable($0) },
                    onPlay: { play(shuffled: false) },
                    onShuffle: { play(shuffled: true) }
                ) {
                    MosaicView(
                        covers: playlist.covers,
                        loader: session.artwork,
                        pixelSize: 600,
                        side: 240
                    )
                }
                .listRowSeparator(.hidden)
            }
            Section {
                if let list = page.songs {
                    let entries = list.sections.flatMap(\.entries)
                    if entries.isEmpty {
                        Text("No Songs Yet", bundle: #bundle)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(entries) { entry in
                            SongRow(song: entry.song, session: session) {
                                session.playback.play(
                                    list.songs,
                                    startingAt: entry.index,
                                    shuffled: false,
                                    source: .playlist(playlist.id)
                                )
                            }
                        }
                    }
                } else {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                }
            }
        }
        .listSectionSpacing(16)
        .listStyle(.plain)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        enqueue(next: true)
                    } label: {
                        Label {
                            Text("Play Next", bundle: #bundle)
                        } icon: {
                            Image(systemName: "text.line.first.and.arrowtriangle.forward")
                        }
                    }
                    Button {
                        enqueue(next: false)
                    } label: {
                        Label {
                            Text("Play Last", bundle: #bundle)
                        } icon: {
                            Image(systemName: "text.line.last.and.arrowtriangle.forward")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel(Text("More", bundle: #bundle))
                .accessibilityIdentifier("page.more")
            }
        }
    }

    /// Adds the playlist to the queue with Play Next or Play Last, showing a failure under the buttons.
    ///
    /// - Parameter next: Whether the songs play next or last.
    private func enqueue(next: Bool) {
        Task {
            playError = nil
            playError = await session.enqueue(.playlist(page.playlist.id), next: next)
        }
    }

    /// The song count and rounded-up minutes line.
    private func detailsText(_ playlist: Playlist) -> String {
        let countText = String(localized: "\(playlist.songCount) songs", bundle: #bundle)
        guard playlist.duration > 0 else { return countText }
        return "\(countText) - \(minuteTotal(playlist.duration)) min"
    }

    /// The generated-playlist note, when a service generated the playlist.
    private func generatedNote(_ playlist: Playlist) -> String? {
        guard let generatedBy = playlist.generatedBy, !generatedBy.isEmpty else { return nil }
        let first = String(
            format: String(localized: "Generated by %@", bundle: #bundle),
            generatedBy
        )
        guard let expiresAt = playlist.expiresAt else {
            let second = String(localized: "Refreshes daily", bundle: #bundle)
            return first + "\n" + second
        }
        let dateText = expiresAt.formatted(date: .numeric, time: .omitted)
        let second = String(
            format: String(localized: "Refreshes daily - expires %@", bundle: #bundle),
            dateText
        )
        return first + "\n" + second
    }

    /// Starts or shuffles the playlist.
    private func play(shuffled: Bool) {
        Task {
            playError = nil
            playError = await session.play(.playlist(page.playlist.id), shuffled: shuffled)
        }
    }
}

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
            refresh: { [sync = session.sync] in
                await sync.refreshPlaylist(playlistID)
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

/// The question before a change that makes a generated playlist the listener's own.
///
/// It keeps what it asks about in its item, so its text stays the same when the playlist changes meanwhile.
private struct GeneratedPlaylistQuestion<Item>: ViewModifier {
    /// The question.
    let title: LocalizedStringResource
    /// The name of the button that agrees.
    let action: LocalizedStringResource
    /// What the listener asked for; the question is up while it is set.
    @Binding var item: Item?
    /// What agreeing does to the playlist.
    let message: (Item) -> Text
    /// Called when the listener agrees.
    let onConfirm: (Item) -> Void

    /// The content with the question over it.
    ///
    /// - Parameter content: The content.
    /// - Returns: The content with the alert.
    func body(content: Content) -> some View {
        content.alert(title, item: $item) { item in
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: #bundle)
            }
            Button {
                onConfirm(item)
            } label: {
                Text(action)
            }
        } message: { item in
            message(item)
        }
    }
}

/// One loaded playlist page.
private struct PlaylistContent: View {
    let session: SessionModel
    let page: PlaylistPage

    @Environment(Router.self) private var router
    @State private var playError: HSError?
    @State private var actionFailure: String?
    @State private var confirmingDelete = false
    @State private var isDeleting = false
    @State private var actionRunning = false
    @State private var editModel: PlaylistEditModel?
    @State private var confirmingGeneratedEdit: GeneratedEdit?
    /// The generated playlist the listener wants to share, as it was when they asked.
    @State private var confirmingShare: Playlist?
    /// The generated playlist the listener wants to stop sharing, as it was when they asked.
    @State private var confirmingStopSharing: Playlist?

    /// An edit of a generated playlist that waits for the listener to agree.
    private struct GeneratedEdit {
        /// What the edit does.
        enum Change {
            /// Open the edit sheet.
            case open
            /// Remove the row at a position of the songs shown when the listener asked.
            case remove(Int, songs: [Song])
        }

        /// The name of the service that generates the playlist.
        let generator: String
        /// The edit itself.
        let change: Change
    }

    /// The page content.
    var body: some View {
        let playlist = page.playlist
        let songs = page.songs?.songs ?? []
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                PageHeader(
                    title: playlist.name,
                    subtitle: detailsText(playlist),
                    note: noteText(playlist),
                    message: actionFailure ?? session.failureText(for: page.playlist.id) ?? playFailureText(playError),
                    playable: !songs.isEmpty && songs.contains { session.canPlayNow($0) },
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
                .pageRow()
                if let list = page.songs {
                    let entries = list.sections.flatMap(\.entries)
                    if entries.isEmpty {
                        Text("No Songs Yet", bundle: #bundle)
                            .foregroundStyle(.secondary)
                            .pageRow()
                    } else {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                                SongRow(
                                    song: entry.song,
                                    session: session,
                                    isPageRow: true,
                                    onRemove: session.owns(playlist) ? {
                                        requestRemove(at: entry.index, songs: list.songs, playlist: playlist)
                                    } : nil,
                                    isRemoveDisabled: actionRunning
                                ) {
                                    session.playback.play(
                                        list.songs,
                                        startingAt: entry.index,
                                        shuffled: false,
                                        source: .playlist(playlist.id)
                                    )
                                }
                                .pageRowSeparator(index < entries.count - 1, leading: SongRow.titleEdge)
                            }
                        }
                    }
                } else {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                    .pageRow()
                }
            }
        }
        .pageBottomSpace(endsWithListRow: true)
        .confirmationDialog(
            Text("Delete Playlist?", bundle: #bundle),
            isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                Task { await delete(playlist) }
            } label: {
                Text("Delete Playlist", bundle: #bundle)
            }
            .accessibilityIdentifier("playlist.confirmDelete")
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: #bundle)
            }
        } message: {
            Text(verbatim: deleteMessage(playlist))
        }
        .modifier(GeneratedPlaylistQuestion(
            title: LocalizedStringResource("Edit This Playlist?", bundle: #bundle),
            action: LocalizedStringResource("Edit Playlist", bundle: #bundle),
            item: $confirmingGeneratedEdit,
            message: { edit in
                Text(
                    "This playlist is generated by \(edit.generator) and refreshes daily. Editing it makes it yours: it stops refreshing and no longer expires.",
                    bundle: #bundle
                )
            },
            onConfirm: confirmGenerated
        ))
        .modifier(GeneratedPlaylistQuestion(
            title: LocalizedStringResource("Share This Playlist?", bundle: #bundle),
            action: LocalizedStringResource("Share", bundle: #bundle),
            item: $confirmingShare,
            message: { playlist in
                Text(
                    "This playlist is generated by \(playlist.generatedBy ?? "") and refreshes daily. Sharing it makes it yours: it stops refreshing and no longer expires.",
                    bundle: #bundle
                )
            },
            onConfirm: { playlist in
                Task { await share(playlist) }
            }
        ))
        .modifier(GeneratedPlaylistQuestion(
            title: LocalizedStringResource("Stop Sharing This Playlist?", bundle: #bundle),
            action: LocalizedStringResource("Stop Sharing", bundle: #bundle),
            item: $confirmingStopSharing,
            message: { playlist in
                Text(
                    "This playlist is generated by \(playlist.generatedBy ?? "") and refreshes daily. Changing its sharing makes it yours: it stops refreshing and no longer expires.",
                    bundle: #bundle
                )
            },
            onConfirm: { playlist in
                Task { await share(playlist) }
            }
        ))
        .sheet(item: $editModel) { model in
            PlaylistEditSheet(session: session, model: model) {
                actionFailure = nil
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                DownloadButton(session: session, source: .playlist(playlist.id), songs: songs)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    QueueButtons { next in
                        enqueue(next: next)
                    }
                    StartRadioButton(session: session, seed: .playlist(playlist.id))
                    Button {
                        router.addition = .collection(.playlist(playlist.id))
                    } label: {
                        Label {
                            Text("Add to Playlist", bundle: #bundle)
                        } icon: {
                            Image(systemName: "text.badge.plus")
                        }
                    }
                    .disabled(!session.isServerReachable)
                    if session.owns(playlist) {
                        Divider()
                        Button {
                            requestEdit(playlist: playlist, songs: songs)
                        } label: {
                            Label {
                                Text("Edit", bundle: #bundle)
                            } icon: {
                                Image(systemName: "pencil")
                            }
                        }
                        .disabled(actionRunning || page.songs == nil || !session.isServerReachable)
                        .accessibilityIdentifier("playlist.edit")
                        Button {
                            requestShare(playlist)
                        } label: {
                            Label {
                                Text(playlist.isPublic ? "Stop Sharing" : "Share on This Server", bundle: #bundle)
                            } icon: {
                                Image(systemName: playlist.isPublic ? "person.crop.circle.badge.minus" : "person.2")
                            }
                        }
                        .disabled(actionRunning || !session.isServerReachable)
                        .accessibilityIdentifier("playlist.share")
                        if playlist.isTemporary {
                            Button {
                                Task { await keep(playlist) }
                            } label: {
                                Label {
                                    Text("Keep Playlist", bundle: #bundle)
                                } icon: {
                                    Image(systemName: "pin")
                                }
                            }
                            .disabled(actionRunning || !session.isServerReachable)
                            .accessibilityIdentifier("playlist.keep")
                        }
                        Divider()
                        Button(role: .destructive) {
                            confirmingDelete = true
                        } label: {
                            Label {
                                Text("Delete Playlist", bundle: #bundle)
                            } icon: {
                                Image(systemName: "trash")
                            }
                        }
                        .tint(.red)
                        .disabled(isDeleting || actionRunning || !session.isServerReachable)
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
            actionFailure = nil
            playError = nil
            playError = await session.enqueue(.playlist(page.playlist.id), next: next)
        }
    }

    /// The song count and rounded-up minutes line, led by the owner when the
    /// playlist belongs to someone else.
    private func detailsText(_ playlist: Playlist) -> String {
        let countText = String(localized: "\(playlist.songCount) songs", bundle: #bundle)
        let body: String
        if playlist.duration > 0 {
            body = "\(countText) - \(minuteTotal(playlist.duration)) min"
        } else {
            body = countText
        }
        if !playlist.owner.isEmpty, !session.owns(playlist) {
            return String(format: String(localized: "By %@ - %@", bundle: #bundle), playlist.owner, body)
        }
        return body
    }

    /// The question's message when deleting a playlist.
    ///
    /// - Parameter playlist: The playlist to delete.
    /// - Returns: The words of the question.
    private func deleteMessage(_ playlist: Playlist) -> String {
        var text = String(
            localized: "Songs that are only in this playlist also leave your library.",
            bundle: #bundle
        )
        if let generatedBy = playlist.generatedBy, !generatedBy.isEmpty {
            text += " " + String(
                format: String(localized: "%@ creates it again at its next refresh.", bundle: #bundle),
                generatedBy
            )
        }
        return text
    }

    /// Deletes the playlist, removing its page from every tab on success.
    ///
    /// - Parameter playlist: The playlist to delete.
    private func delete(_ playlist: Playlist) async {
        guard !isDeleting else { return }
        isDeleting = true
        actionFailure = nil
        let error = await session.playlists.delete(playlist)
        isDeleting = false
        if error != nil {
            actionFailure = String(localized: "Could not delete the playlist.", bundle: #bundle)
            return
        }
        router.remove(.playlist(playlist.id))
    }

    /// The header note: "Shared on This Server" when shared, and the generated
    /// note when a service generated the playlist.
    ///
    /// - Parameter playlist: The playlist.
    /// - Returns: The note, or nil when there is none.
    private func noteText(_ playlist: Playlist) -> String? {
        var lines: [String] = []
        if playlist.isPublic {
            lines.append(String(localized: "Shared on This Server", bundle: #bundle))
        }
        if let generatedBy = playlist.generatedBy, !generatedBy.isEmpty {
            let first = String(
                format: String(localized: "Generated by %@", bundle: #bundle),
                generatedBy
            )
            let second: String
            if let expiresAt = playlist.expiresAt {
                let dateText = expiresAt.formatted(date: .numeric, time: .omitted)
                second = String(
                    format: String(localized: "Refreshes daily - expires %@", bundle: #bundle),
                    dateText
                )
            } else {
                second = String(localized: "Refreshes daily", bundle: #bundle)
            }
            lines.append(first)
            lines.append(second)
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Opens the edit sheet for an owned playlist, asking first for a generated one.
    ///
    /// - Parameters:
    ///   - playlist: The playlist.
    ///   - songs: Its songs, in order.
    private func requestEdit(playlist: Playlist, songs: [Song]) {
        if let generator = playlist.generatedBy {
            confirmingGeneratedEdit = GeneratedEdit(generator: generator, change: .open)
        } else {
            openEdit(playlist: playlist, songs: songs)
        }
    }

    /// Opens the edit sheet over the current songs.
    ///
    /// - Parameters:
    ///   - playlist: The playlist.
    ///   - songs: Its songs, in order.
    private func openEdit(playlist: Playlist, songs: [Song]) {
        actionFailure = nil
        editModel = session.playlists.edit(playlist, songs: songs)
    }

    /// Asks before removing a row from a generated playlist.
    ///
    /// - Parameters:
    ///   - index: The song's position.
    ///   - songs: The playlist's songs, in order.
    ///   - playlist: The playlist.
    private func requestRemove(at index: Int, songs: [Song], playlist: Playlist) {
        if let generator = playlist.generatedBy {
            confirmingGeneratedEdit = GeneratedEdit(
                generator: generator,
                change: .remove(index, songs: songs)
            )
        } else {
            Task { await remove(at: index, songs: songs, playlist: playlist) }
        }
    }

    /// Removes one song with the edit model, showing a failure under the header.
    ///
    /// - Parameters:
    ///   - index: The song's position.
    ///   - songs: The playlist's songs, in order.
    ///   - playlist: The playlist.
    private func remove(at index: Int, songs: [Song], playlist: Playlist) async {
        guard !actionRunning else { return }
        actionRunning = true
        actionFailure = nil
        let model = session.playlists.edit(playlist, songs: songs)
        model.remove(rowID: index)
        let outcome = await model.save()
        actionRunning = false
        switch outcome {
        case .saved:
            break
        case .changedElsewhere:
            actionFailure = String(
                localized: "This playlist changed somewhere else. Try again.",
                bundle: #bundle
            )
        case .orderNotSaved, .failed:
            actionFailure = String(localized: "Could not save the playlist.", bundle: #bundle)
        }
    }

    /// Runs the edit of a generated playlist that the listener confirmed.
    ///
    /// - Parameter edit: The confirmed edit.
    private func confirmGenerated(_ edit: GeneratedEdit) {
        switch edit.change {
        case .open:
            guard let songs = page.songs?.songs else { return }
            openEdit(playlist: page.playlist, songs: songs)
        case .remove(let index, let songs):
            Task { await remove(at: index, songs: songs, playlist: page.playlist) }
        }
    }

    /// Toggles sharing, asking first for a generated playlist.
    ///
    /// - Parameter playlist: The playlist.
    private func requestShare(_ playlist: Playlist) {
        if playlist.generatedBy == nil {
            Task { await share(playlist) }
        } else if playlist.isPublic {
            confirmingStopSharing = playlist
        } else {
            confirmingShare = playlist
        }
    }

    /// Saves the new sharing state, showing a failure under the header.
    ///
    /// - Parameter playlist: The playlist as it was when the listener asked; its sharing is turned around.
    private func share(_ playlist: Playlist) async {
        guard !actionRunning else { return }
        actionRunning = true
        actionFailure = nil
        let error = await session.playlists.setPublic(!playlist.isPublic, of: playlist)
        actionRunning = false
        if error != nil {
            actionFailure = String(localized: "Could not change sharing.", bundle: #bundle)
        }
    }

    /// Keeps a generated playlist from expiring, showing a failure under the header.
    ///
    /// - Parameter playlist: The playlist.
    private func keep(_ playlist: Playlist) async {
        guard !actionRunning else { return }
        actionRunning = true
        actionFailure = nil
        let error = await session.playlists.keep(playlist)
        actionRunning = false
        if error != nil {
            actionFailure = String(localized: "Could not keep this playlist.", bundle: #bundle)
        }
    }

    /// Starts or shuffles the playlist.
    private func play(shuffled: Bool) {
        Task {
            actionFailure = nil
            playError = nil
            playError = await session.play(.playlist(page.playlist.id), shuffled: shuffled)
        }
    }
}

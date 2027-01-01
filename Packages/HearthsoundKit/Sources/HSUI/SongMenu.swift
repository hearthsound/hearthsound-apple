// SPDX-License-Identifier: MPL-2.0
// SongMenu: the like, dislike, rating, library and navigation entries of one entity.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The menu entries for one song, album or artist: like, dislike, rating,
/// library membership, and Go to Album or Artist when those are known.
struct SongMenu: View {
    /// The signed-in session.
    let session: SessionModel
    /// The entity's client id.
    let id: String
    /// The opinion shown before the tap.
    let feedback: Feedback
    /// Whether the library holds the entity.
    let inLibrary: Bool
    /// The album to open with Go to Album, when any.
    var albumID: String?
    /// The artist to open with Go to Artist, when any.
    var artistID: String?
    /// The song the menu belongs to, when it is one song; adds Play Next and Play Last.
    var song: Song?
    /// Removes the song from the playlist whose menu this is, when any.
    var onRemove: (() -> Void)?
    /// Removes the song from the queue whose menu this is, when any.
    var onRemoveFromQueue: (() -> Void)?
    /// Whether removing has to wait, as while another change to the playlist is being saved.
    var isRemoveDisabled = false

    @Environment(Router.self) private var router

    /// The menu entries.
    var body: some View {
        if let song {
            QueueButtons { next in
                session.enqueue(song, next: next)
            }
            .disabled(!session.canPlayNow(song))
            StartRadioButton(session: session, seed: .track(song.id))
                .disabled(!session.isServerReachable)
            Button {
                router.addition = .song(song)
            } label: {
                Label {
                    Text("Add to Playlist", bundle: #bundle)
                } icon: {
                    Image(systemName: "text.badge.plus")
                }
            }
            .disabled(!session.isServerReachable)
            if session.account.canDownload {
                downloadButton(song: song)
            }
            if let onRemove {
                Button(role: .destructive) {
                    onRemove()
                } label: {
                    Label {
                        Text("Remove from Playlist", bundle: #bundle)
                    } icon: {
                        Image(systemName: "minus.circle")
                    }
                }
                .tint(.red)
                .disabled(isRemoveDisabled)
            }
            if let onRemoveFromQueue {
                Button(role: .destructive) {
                    onRemoveFromQueue()
                } label: {
                    Label {
                        Text("Remove from Queue", bundle: #bundle)
                    } icon: {
                        Image(systemName: "minus.circle")
                    }
                }
                .tint(.red)
            }
            Divider()
        }
        Button {
            session.actions.toggleLike(id: id, feedback: feedback)
        } label: {
            Label {
                Text(feedback.isLiked ? "Remove Like" : "Like", bundle: #bundle)
            } icon: {
                Image(systemName: feedback.isLiked ? "heart.slash" : "heart")
            }
        }
        Button(role: feedback.isDisliked ? nil : .destructive) {
            session.actions.toggleDislike(id: id, feedback: feedback)
        } label: {
            Label {
                Text(feedback.isDisliked ? "Remove Dislike" : "Dislike", bundle: #bundle)
            } icon: {
                Image(systemName: "hand.thumbsdown")
            }
        }
        .tint(feedback.isDisliked ? nil : Color.red)
        Divider()
        RatingMenu(rating: feedback.rating) { star in
            session.actions.rate(star, id: id, feedback: feedback)
        }
        Divider()
        Button(role: inLibrary ? .destructive : nil) {
            session.actions.setInLibrary(!inLibrary, id: id, current: inLibrary)
        } label: {
            Label {
                Text(inLibrary ? "Remove from Library" : "Add to Library", bundle: #bundle)
            } icon: {
                Image(systemName: inLibrary ? "minus.circle" : "plus.circle")
            }
        }
        .tint(inLibrary ? Color.red : nil)
        if hasAlbum || hasArtist {
            Divider()
        }
        if let albumID, !albumID.isEmpty {
            Button {
                router.open(.album(albumID))
            } label: {
                Label {
                    Text("Go to Album", bundle: #bundle)
                } icon: {
                    Image(systemName: "square.stack")
                }
            }
        }
        if let artistID, !artistID.isEmpty {
            Button {
                router.open(.artist(artistID))
            } label: {
                Label {
                    Text("Go to Artist", bundle: #bundle)
                } icon: {
                    Image(systemName: "music.mic")
                }
            }
        }
    }

    /// The Download, Try Again or Remove Download entry of one song.
    ///
    /// A download held only by albums or playlists can only be stopped or removed there, so the
    /// entry is disabled and names the first holder.
    ///
    /// - Parameter song: The song the menu belongs to.
    /// - Returns: The menu buttons.
    @ViewBuilder
    private func downloadButton(song: Song) -> some View {
        let holders = session.downloads.holders(of: song.id)
        let isDone = session.downloads.done.contains(song.id)
        let item = session.downloads.items[song.id]
        if isDone {
            removeDownloadButton(song: song, holders: holders, title: "Remove Download")
        } else if !holders.isEmpty {
            if let item, case .failed = item.state {
                Button {
                    session.downloads.retry(songID: song.id)
                } label: {
                    Label {
                        Text("Try Again", bundle: #bundle)
                    } icon: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .accessibilityIdentifier("song.retry")
            }
            removeDownloadButton(song: song, holders: holders, title: "Stop Downloading")
        } else {
            Button {
                session.downloads.add(song: song)
            } label: {
                Label {
                    Text("Download", bundle: #bundle)
                } icon: {
                    Image(systemName: "arrow.down.circle")
                }
            }
            .disabled(!session.isServerReachable)
            .accessibilityIdentifier("song.download")
        }
    }

    /// The Remove Download or Stop Downloading entry of one song.
    ///
    /// - Parameters:
    ///   - song: The song the menu belongs to.
    ///   - holders: The sources holding the song.
    ///   - title: The entry's title.
    /// - Returns: The menu button.
    @ViewBuilder
    private func removeDownloadButton(song: Song, holders: [DownloadSource], title: LocalizedStringKey) -> some View {
        let canRemove = holders.isEmpty || holders.contains(.songs)
        Button(role: .destructive) {
            session.downloads.remove(songID: song.id)
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title, bundle: #bundle)
                    if let holder = holders.first, !canRemove {
                        Text(verbatim: String(
                            format: String(localized: "Downloaded with %@", bundle: #bundle),
                            holderName(holder, song: song)
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            } icon: {
                Image(systemName: "trash")
            }
        }
        .tint(.red)
        .disabled(!canRemove)
        .accessibilityIdentifier("song.download")
    }

    /// The name a download source shows for itself.
    ///
    /// - Parameters:
    ///   - source: The source holding the song.
    ///   - song: The song, for its album title.
    /// - Returns: The localized name.
    private func holderName(_ source: DownloadSource, song: Song) -> String {
        switch source {
        case .album(let id):
            if id == song.albumID, let title = song.albumTitle, !title.isEmpty {
                return title
            }
            return String(localized: "Album", bundle: #bundle)
        case .playlist(let id):
            return session.library.storedPlaylists()?.first { $0.id == id }?.name
                ?? String(localized: "Playlist", bundle: #bundle)
        case .liked:
            return String(localized: "Liked Songs", bundle: #bundle)
        case .songs:
            return String(localized: "Downloaded Songs", bundle: #bundle)
        }
    }

    /// Whether Go to Album is offered.
    private var hasAlbum: Bool {
        guard let albumID else { return false }
        return !albumID.isEmpty
    }

    /// Whether Go to Artist is offered.
    private var hasArtist: Bool {
        guard let artistID else { return false }
        return !artistID.isEmpty
    }
}

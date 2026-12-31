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
    /// Whether removing has to wait, as while another change to the playlist is being saved.
    var isRemoveDisabled = false

    @Environment(Router.self) private var router

    /// The menu entries.
    var body: some View {
        if let song {
            QueueButtons { next in
                session.enqueue(song, next: next)
            }
            .disabled(!session.isPlayable(song))
            StartRadioButton(session: session, seed: .track(song.id))
            Button {
                router.addition = .song(song)
            } label: {
                Label {
                    Text("Add to Playlist", bundle: #bundle)
                } icon: {
                    Image(systemName: "text.badge.plus")
                }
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
                .disabled(isRemoveDisabled)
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
        Button {
            session.actions.toggleDislike(id: id, feedback: feedback)
        } label: {
            Label {
                Text(feedback.isDisliked ? "Remove Dislike" : "Dislike", bundle: #bundle)
            } icon: {
                Image(systemName: "hand.thumbsdown")
            }
        }
        Divider()
        RatingMenu(rating: feedback.rating) { star in
            session.actions.rate(star, id: id, feedback: feedback)
        }
        Divider()
        Button {
            session.actions.setInLibrary(!inLibrary, id: id, current: inLibrary)
        } label: {
            Label {
                Text(inLibrary ? "Remove from Library" : "Add to Library", bundle: #bundle)
            } icon: {
                Image(systemName: inLibrary ? "minus.circle" : "plus.circle")
            }
        }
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

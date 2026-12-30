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

    @Environment(Router.self) private var router

    /// The menu entries.
    var body: some View {
        if let song {
            Button {
                session.enqueue(song, next: true)
            } label: {
                Label {
                    Text("Play Next", bundle: #bundle)
                } icon: {
                    Image(systemName: "text.line.first.and.arrowtriangle.forward")
                }
            }
            .disabled(!session.isPlayable(song))
            Button {
                session.enqueue(song, next: false)
            } label: {
                Label {
                    Text("Play Last", bundle: #bundle)
                } icon: {
                    Image(systemName: "text.line.last.and.arrowtriangle.forward")
                }
            }
            .disabled(!session.isPlayable(song))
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
        Picker(selection: ratingBinding) {
            Text("No Rating", bundle: #bundle).tag(0)
            ForEach(1...5, id: \.self) { star in
                Text(verbatim: "\(star)").tag(star)
            }
        } label: {
            Label {
                Text("Rating", bundle: #bundle)
            } icon: {
                Image(systemName: "star")
            }
        }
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

    /// The rating picker's binding; picking the current rating clears it.
    private var ratingBinding: Binding<Int> {
        Binding(
            get: { feedback.rating },
            set: { newValue in
                let target = newValue == feedback.rating ? 0 : newValue
                session.actions.setRating(target, id: id, feedback: feedback)
            }
        )
    }
}

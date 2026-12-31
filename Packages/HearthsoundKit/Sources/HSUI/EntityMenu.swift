// SPDX-License-Identifier: MPL-2.0
// EntityMenu: the queue, like, rating and library entries of an album or artist.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// Play Next and Play Last for one song, album or playlist.
struct QueueButtons: View {
    /// Called with true for Play Next and false for Play Last.
    let onAdd: (Bool) -> Void

    /// The two queue entries.
    var body: some View {
        Button {
            onAdd(true)
        } label: {
            Label {
                Text("Play Next", bundle: #bundle)
            } icon: {
                Image(systemName: "text.line.first.and.arrowtriangle.forward")
            }
        }
        Button {
            onAdd(false)
        } label: {
            Label {
                Text("Play Last", bundle: #bundle)
            } icon: {
                Image(systemName: "text.line.last.and.arrowtriangle.forward")
            }
        }
    }
}

/// The menu entries of an album or artist: queue, like, rating and library
/// membership.
struct EntityMenu: View {
    /// The signed-in session.
    let session: SessionModel
    /// The entity's client id.
    let id: String
    /// The opinion shown before the tap.
    let feedback: Feedback
    /// Whether the library holds the entity.
    let inLibrary: Bool
    /// The collection for Play Next and Play Last; nil leaves them out.
    var collection: SongCollection?
    /// Whether the like toggle is offered.
    var showsLike = false
    /// Reads the opinion at the moment of a tap; for menus that keep the values they were opened with.
    var current: (() -> Feedback)?
    /// Called with the failure of Play Next or Play Last, or nil on success.
    var onFailure: ((HSError?) -> Void)?

    /// The menu entries.
    var body: some View {
        if let collection {
            QueueButtons { next in
                Task {
                    let error = await session.enqueue(collection, next: next)
                    onFailure?(error)
                }
            }
            Divider()
        }
        if showsLike {
            Button {
                session.actions.toggleLike(id: id, feedback: current?() ?? feedback)
            } label: {
                Label {
                    Text(feedback.isLiked ? "Remove Like" : "Like", bundle: #bundle)
                } icon: {
                    Image(systemName: feedback.isLiked ? "heart.slash" : "heart")
                }
            }
            Divider()
        }
        RatingStars(rating: feedback.rating) { star in
            session.actions.rate(star, id: id, feedback: current?() ?? feedback)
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
    }
}

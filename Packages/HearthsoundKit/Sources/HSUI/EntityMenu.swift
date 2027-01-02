// SPDX-License-Identifier: MPL-2.0
// EntityMenu: the queue, like, rating and library entries of an album or artist.
import Foundation
import HSDesign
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

/// Start Radio for one seed, disabled while that seed starts or the server cannot be reached.
struct StartRadioButton: View {
    /// The signed-in session.
    let session: SessionModel
    /// The station seed.
    let seed: StationSeed
    /// Whether the button sits in a page header, where its name is short and a spinner replaces it while the
    /// station starts, instead of in a menu.
    var isInHeader = false

    /// The button.
    var body: some View {
        let isStarting = session.stations.isStarting(seed)
        if isInHeader {
            BusyButton(
                Text("Radio", bundle: #bundle),
                systemImage: "dot.radiowaves.left.and.right",
                isBusy: isStarting,
                style: .bordered,
                accessibilityTitle: Text("Start Radio", bundle: #bundle)
            ) {
                Task {
                    await session.stations.start(seed)
                }
            }
            .disabled(isStarting || !session.isServerReachable)
        } else {
            // A menu shows no spinner, so the entry dims while the station starts.
            Button {
                Task {
                    await session.stations.start(seed)
                }
            } label: {
                Label {
                    Text("Start Radio", bundle: #bundle)
                } icon: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                }
            }
            .disabled(isStarting || !session.isServerReachable)
        }
    }
}

/// The menu entries of an album or artist: queue, like, rating and library
/// membership.
struct EntityMenu: View {
    /// The signed-in session.
    let session: SessionModel
    @Environment(Router.self) private var router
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
            if let seed = collection.stationSeed {
                StartRadioButton(session: session, seed: seed)
                Button {
                    router.addition = .collection(collection)
                } label: {
                    Label {
                        Text("Add to Playlist", bundle: #bundle)
                    } icon: {
                        Image(systemName: "text.badge.plus")
                    }
                }
                .disabled(!session.isServerReachable)
            }
            Divider()
        }
        if showsLike {
            Button {
                session.actions.toggleLike(id: id, feedback: feedback)
            } label: {
                Label {
                    Text(feedback.isLiked ? "Remove Like" : "Like", bundle: #bundle)
                } icon: {
                    Image(systemName: feedback.isLiked ? "heart.slash" : "heart")
                }
            }
            Divider()
        }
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
    }
}

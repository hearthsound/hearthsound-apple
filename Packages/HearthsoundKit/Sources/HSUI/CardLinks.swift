// SPDX-License-Identifier: MPL-2.0
// CardLinks: album, artist and playlist cards that open their page and carry a long-press menu.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// An album card that opens its page and offers its menu on a long press.
struct AlbumCardLink: View {
    /// The signed-in session.
    let session: SessionModel
    /// The album shown.
    let album: Album
    /// The title the card shows, after the edition labels.
    let title: String
    /// The line under the title.
    let subtitle: String
    /// The card width, or nil to fill the proposed width.
    var width: CGFloat? = CardLayout.shelfWidth
    /// Whether an album in the library shows the check mark on its cover.
    var showsLibraryMark = false

    /// The last Play Next or Play Last failure, cleared after five seconds.
    @State private var playError: HSError?

    @Environment(Router.self) private var router

    /// The card: a tap opens the album page and a long press opens the menu.
    var body: some View {
        Menu {
            CardMenu(
                session: session,
                id: album.id,
                fallbackInLibrary: album.inLibrary,
                collection: .album(album.id)
            ) { error in
                playError = error
            }
        } label: {
            AlbumCard(
                album: album,
                title: title,
                subtitle: subtitle,
                loader: session.artwork,
                width: width,
                showsLibraryMark: showsLibraryMark,
                failure: failureText
            )
        } primaryAction: {
            router.open(.album(album.id))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .task(id: playError) {
            guard playError != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            playError = nil
        }
    }

    /// The failure message shown on the card, when any.
    private var failureText: String? {
        session.actions.failures[album.id]?.message ?? playFailureText(playError)
    }
}

/// An artist card that opens its page and offers its menu on a long press.
struct ArtistCardLink: View {
    /// The signed-in session.
    let session: SessionModel
    /// The artist shown.
    let artist: Artist
    /// The card width, or nil to fill the proposed width.
    var width: CGFloat? = CardLayout.artistShelfWidth
    /// Whether an artist in the library shows the check mark on the portrait.
    var showsLibraryMark = false
    /// Whether the card keeps the space for a subtitle under the name empty.
    var reservesSubtitle = false

    /// The last Play Next or Play Last failure, cleared after five seconds.
    @State private var playError: HSError?

    @Environment(Router.self) private var router

    /// The card: a tap opens the artist page and a long press opens the menu.
    var body: some View {
        Menu {
            CardMenu(
                session: session,
                id: artist.id,
                fallbackInLibrary: artist.inLibrary,
                collection: .artist(artist.id)
            ) { error in
                playError = error
            }
        } label: {
            ArtistCard(
                artist: artist,
                loader: session.artwork,
                width: width,
                showsLibraryMark: showsLibraryMark,
                reservesSubtitle: reservesSubtitle,
                failure: failureText
            )
        } primaryAction: {
            router.open(.artist(artist.id))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .task(id: playError) {
            guard playError != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            playError = nil
        }
    }

    /// The failure message shown on the card, when any.
    private var failureText: String? {
        session.actions.failures[artist.id]?.message ?? playFailureText(playError)
    }
}

/// A playlist card that opens its page and offers Play Next and Play Last on
/// a long press.
struct PlaylistCardLink: View {
    /// The signed-in session.
    let session: SessionModel
    /// The playlist shown.
    let playlist: Playlist

    /// The last Play Next or Play Last failure, cleared after five seconds.
    @State private var playError: HSError?

    @Environment(Router.self) private var router

    /// The card: a tap opens the playlist page and a long press opens the menu.
    var body: some View {
        Menu {
            QueueButtons { next in
                Task {
                    playError = await session.enqueue(.playlist(playlist.id), next: next)
                }
            }
        } label: {
            PlaylistCard(
                playlist: playlist,
                loader: session.artwork,
                failure: failureText
            )
        } primaryAction: {
            router.open(.playlist(playlist.id))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .task(id: playError) {
            guard playError != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            playError = nil
        }
    }

    /// The failure message shown on the card, when any.
    private var failureText: String? {
        session.actions.failures[playlist.id]?.message ?? playFailureText(playError)
    }
}

/// The long-press menu of an album or artist card.
///
/// The opinion and library membership are read when the menu opens, because
/// an open long-press menu keeps the values it was built with.
private struct CardMenu: View {
    /// The signed-in session.
    let session: SessionModel
    /// The entity's client id.
    let id: String
    /// Whether the card's model says the library holds the entity, used when
    /// no status is stored.
    let fallbackInLibrary: Bool
    /// The collection for Play Next and Play Last.
    let collection: SongCollection
    /// Called with the failure of Play Next or Play Last, or nil on success.
    let onPlayFailure: (HSError?) -> Void

    /// The menu entries.
    var body: some View {
        let status = session.entityStatuses[id]
        EntityMenu(
            session: session,
            id: id,
            feedback: status?.feedback ?? Feedback(),
            inLibrary: status?.inLibrary ?? fallbackInLibrary,
            collection: collection,
            showsLike: true,
            current: { session.entityStatuses[id]?.feedback ?? Feedback() },
            onFailure: onPlayFailure
        )
    }
}

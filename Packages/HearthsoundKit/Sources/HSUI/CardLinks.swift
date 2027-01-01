// SPDX-License-Identifier: MPL-2.0
// CardLinks: album, artist and playlist cards that open their page and carry a long-press menu.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// A card that opens a page on a tap and lifts with its menu on a long press.
///
/// Never put it in a `List` row: the whole row would lift and open the menu of
/// its first card.
private struct CardLink<Card: View, Entries: View>: View {
    /// The page a tap opens.
    let route: Route
    /// The last Play Next or Play Last failure, cleared after five seconds.
    @Binding var playError: HSError?
    /// The card shown.
    let card: Card
    /// The menu entries shown on a long press.
    let entries: Entries

    @Environment(Router.self) private var router

    /// Creates a card link.
    ///
    /// - Parameters:
    ///   - route: The page a tap opens.
    ///   - playError: The last Play Next or Play Last failure.
    ///   - card: The card shown.
    ///   - entries: The menu entries shown on a long press.
    init(
        to route: Route,
        playError: Binding<HSError?>,
        @ViewBuilder card: () -> Card,
        @ViewBuilder entries: () -> Entries
    ) {
        self.route = route
        _playError = playError
        self.card = card()
        self.entries = entries()
    }

    /// The card: a tap opens the page and a long press lifts the card with its menu.
    var body: some View {
        Button {
            router.open(route)
        } label: {
            card.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(.contextMenuPreview, Rectangle())
        .contextMenu { entries }
        .task(id: playError) {
            guard playError != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            playError = nil
        }
    }
}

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

    /// The card: a tap opens the album page and a long press opens the menu.
    var body: some View {
        CardLink(to: .album(album.id), playError: $playError) {
            AlbumCard(
                album: shownAlbum,
                title: title,
                subtitle: subtitle,
                loader: session.artwork,
                width: width,
                showsLibraryMark: showsLibraryMark,
                failure: failureText
            )
        } entries: {
            CardMenu(
                session: session,
                id: album.id,
                fallbackInLibrary: album.inLibrary,
                collection: .album(album.id)
            ) { error in
                playError = error
            }
        }
    }

    /// The album with its newest library membership, which the check mark shows.
    private var shownAlbum: Album {
        guard showsLibraryMark, let inLibrary = session.entityStatuses[album.id]?.inLibrary else {
            return album
        }
        return album.withInLibrary(inLibrary)
    }

    /// The failure message shown on the card, when any.
    private var failureText: String? {
        session.failureText(for: album.id) ?? playFailureText(playError)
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

    /// The card: a tap opens the artist page and a long press opens the menu.
    var body: some View {
        CardLink(to: .artist(artist.id), playError: $playError) {
            ArtistCard(
                artist: shownArtist,
                loader: session.artwork,
                width: width,
                showsLibraryMark: showsLibraryMark,
                reservesSubtitle: reservesSubtitle,
                failure: failureText
            )
        } entries: {
            CardMenu(
                session: session,
                id: artist.id,
                fallbackInLibrary: artist.inLibrary,
                collection: .artist(artist.id)
            ) { error in
                playError = error
            }
        }
    }

    /// The artist with its newest library membership, which the check mark shows.
    private var shownArtist: Artist {
        guard showsLibraryMark, let inLibrary = session.entityStatuses[artist.id]?.inLibrary else {
            return artist
        }
        return artist.withInLibrary(inLibrary)
    }

    /// The failure message shown on the card, when any.
    private var failureText: String? {
        session.failureText(for: artist.id) ?? playFailureText(playError)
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
        CardLink(to: .playlist(playlist.id), playError: $playError) {
            PlaylistCard(
                playlist: playlist,
                loader: session.artwork,
                failure: failureText
            )
        } entries: {
            QueueButtons { next in
                Task {
                    playError = await session.enqueue(.playlist(playlist.id), next: next)
                }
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
        }
    }

    /// The failure message shown on the card, when any.
    private var failureText: String? {
        session.failureText(for: playlist.id) ?? playFailureText(playError)
    }
}

/// The long-press menu of an album or artist card.
///
/// The menu reads the opinion and library membership itself, so a change
/// redraws only the menu and not the cards.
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
            onFailure: onPlayFailure
        )
    }
}

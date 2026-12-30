// SPDX-License-Identifier: MPL-2.0
// Cards: album, artist and playlist cards for grids and shelves, and the Shelf.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// An album card: cover, title and the line under it.
///
/// The card fills the proposed width when `width` is nil, for grids, and has
/// the given width when set, for shelves.
struct AlbumCard: View {
    /// The album shown.
    let album: Album
    /// The title the card shows, after the edition labels.
    let title: String
    /// The line under the title.
    let subtitle: String
    /// The artwork loader.
    let loader: ArtworkLoader
    /// The card width, or nil to fill the proposed width.
    var width: CGFloat? = 160
    /// Whether an album in the library shows the check mark on its cover.
    var showsLibraryMark = false

    /// The card.
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ArtworkView(
                id: album.id,
                symbol: "square.stack",
                loader: loader,
                pixelSize: 600,
                side: width
            )
            .overlay(alignment: .topTrailing) {
                if showsLibraryMark, album.inLibrary {
                    LibraryMarkBadge()
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: accessibilityText))
    }

    /// The text VoiceOver reads.
    private var accessibilityText: String {
        var text = title
        if !subtitle.isEmpty {
            text += ", " + subtitle
        }
        if showsLibraryMark, album.inLibrary {
            text += ", " + String(localized: "In your library", bundle: #bundle)
        }
        return text
    }
}

/// An artist card: round portrait and name.
///
/// The card fills the proposed width when `width` is nil, for grids, and has
/// the given width when set, for shelves.
struct ArtistCard: View {
    /// The artist shown.
    let artist: Artist
    /// The artwork loader.
    let loader: ArtworkLoader
    /// The card width, or nil to fill the proposed width.
    var width: CGFloat? = 120
    /// Whether an artist in the library shows the check mark on the portrait.
    var showsLibraryMark = false

    /// The card.
    var body: some View {
        VStack(spacing: 6) {
            ArtworkView(
                id: artist.id,
                symbol: "music.mic",
                loader: loader,
                pixelSize: 600,
                side: width,
                isCircle: true
            )
            .overlay(alignment: .topTrailing) {
                if showsLibraryMark, artist.inLibrary {
                    LibraryMarkBadge()
                }
            }
            Text(artist.name)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .lineLimit(1)
        }
        .frame(width: width)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: accessibilityText))
    }

    /// The text VoiceOver reads.
    private var accessibilityText: String {
        var text = artist.name
        if showsLibraryMark, artist.inLibrary {
            text += ", " + String(localized: "In your library", bundle: #bundle)
        }
        return text
    }
}

/// A playlist card: cover mosaic, name and song count.
struct PlaylistCard: View {
    /// The playlist shown.
    let playlist: Playlist
    /// The artwork loader.
    let loader: ArtworkLoader
    /// The card width, or nil to fill the proposed width.
    var width: CGFloat? = 160
    /// Whether a generated playlist shows a note under its song count.
    var showsGeneratedNote = true

    /// The card.
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MosaicView(covers: playlist.covers, loader: loader, pixelSize: 600, side: width)
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(verbatim: songCountText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(playlist.name), \(songCountText)"))
    }

    /// The song count line.
    private var songCountText: String {
        String(localized: "\(playlist.songCount) songs", bundle: #bundle)
    }
}

/// The small check mark drawn on a cover for an item in the library.
private struct LibraryMarkBadge: View {
    /// The badge.
    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.title3)
            .symbolRenderingMode(.palette)
            .foregroundStyle(Color.white, Color.black)
            .padding(6)
            .accessibilityHidden(true)
    }
}

/// A card that opens one page. Use it instead of `NavigationLink`: a list row
/// fires every link it contains, so one tap would push them all.
struct CardLink<Card: View>: View {
    /// The route the card opens.
    let route: Route
    /// The card.
    let card: Card

    @Environment(Router.self) private var router

    /// Creates a card link.
    ///
    /// - Parameters:
    ///   - route: The route the card opens.
    ///   - card: The card.
    init(to route: Route, @ViewBuilder card: () -> Card) {
        self.route = route
        self.card = card()
    }

    /// The card, as a plain button opening its route.
    var body: some View {
        Button {
            router.open(route)
        } label: {
            card.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The title row of a shelf: the title, with a chevron when it opens a route.
struct ShelfHeader: View {
    /// The space between a shelf's title row and its content.
    static let contentSpacing: CGFloat = 12

    /// The shelf title.
    let title: String
    /// The route the title opens, when any.
    var route: Route? = nil

    @Environment(Router.self) private var router

    /// The title row.
    var body: some View {
        Group {
            if let route {
                Button {
                    router.open(route)
                } label: {
                    HStack(spacing: 4) {
                        titleText
                        Image(systemName: "chevron.right")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                titleText
            }
        }
        .padding(.horizontal)
    }

    /// The title text.
    private var titleText: some View {
        Text(verbatim: title)
            .font(.title3)
            .fontWeight(.semibold)
            .foregroundStyle(.primary)
    }
}

/// A Home or page shelf: a titled horizontal row of cards.
///
/// The title carries a chevron and opens the section's full list when `route`
/// is set.
struct Shelf<Content: View>: View {
    /// The shelf title.
    let title: String
    /// The route the title opens, when any.
    var route: Route? = nil
    /// The cards of the shelf.
    let content: () -> Content

    /// Creates a shelf.
    ///
    /// - Parameters:
    ///   - title: The shelf title.
    ///   - route: The route the title opens, when any.
    ///   - content: The cards of the shelf.
    init(title: String, route: Route? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.route = route
        self.content = content
    }

    /// The title row and the horizontal row of cards.
    var body: some View {
        VStack(alignment: .leading, spacing: ShelfHeader.contentSpacing) {
            ShelfHeader(title: title, route: route)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    content()
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
        }
    }
}

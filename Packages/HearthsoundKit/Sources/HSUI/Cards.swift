// SPDX-License-Identifier: MPL-2.0
// Cards: album, artist and playlist cards for grids and shelves, and the Shelf.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// The sizes shared by the cards in a shelf.
enum CardLayout {
    /// The width of an album or playlist card in a shelf, and of an artist card
    /// in a shelf that can also hold those.
    static let shelfWidth: CGFloat = 160
    /// The width of an artist card in a shelf of artists only.
    static let artistShelfWidth: CGFloat = 120
}

/// The text under a card. Hidden sample lines set the height, so all cards of
/// a shelf are equally tall.
struct CardText<Content: View>: View {
    /// Whether the card has a second line under its title.
    let hasSubtitle: Bool
    /// Where the content sits in the text block.
    let alignment: Alignment
    /// The title and subtitle of the card.
    @ViewBuilder let content: Content

    /// The hidden sample lines with the content on top.
    var body: some View {
        VStack(spacing: 2) {
            Text(verbatim: "Ag").font(.subheadline)
            if hasSubtitle {
                Text(verbatim: "Ag").font(.caption)
            }
        }
        .hidden()
        .frame(maxWidth: .infinity)
        .overlay(alignment: alignment) { content }
    }
}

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
    var width: CGFloat? = CardLayout.shelfWidth
    /// Whether an album in the library shows the check mark on its cover.
    var showsLibraryMark = false
    /// The failure message shown in place of the subtitle, when any.
    var failure: String? = nil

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
                    CoverBadge(systemImage: "checkmark")
                }
            }
            CardText(hasSubtitle: true, alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline)
                        .lineLimit(1)
                    if let failure {
                        Text(failure)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    } else if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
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
        if let failure {
            text += ", " + failure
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
    var width: CGFloat? = CardLayout.artistShelfWidth
    /// Whether an artist in the library shows the check mark on the portrait.
    var showsLibraryMark = false
    /// Whether the card keeps the space for a subtitle under the name empty,
    /// for a shelf that mixes artist and album cards.
    var reservesSubtitle = false
    /// The failure message shown in place of the name, when any.
    var failure: String? = nil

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
                    CoverBadge(systemImage: "checkmark")
                }
            }
            CardText(hasSubtitle: reservesSubtitle, alignment: .top) {
                if let failure {
                    Text(failure)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                } else {
                    Text(artist.name)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                }
            }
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
        if let failure {
            text += ", " + failure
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
    var width: CGFloat? = CardLayout.shelfWidth
    /// Whether a generated playlist shows a note under its song count.
    var showsGeneratedNote = true
    /// The failure message shown in place of the song count, when any.
    var failure: String? = nil

    /// The card.
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MosaicView(covers: playlist.covers, loader: loader, pixelSize: 600, side: width)
            CardText(hasSubtitle: true, alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name)
                        .font(.subheadline)
                        .lineLimit(1)
                    if let failure {
                        Text(failure)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    } else {
                        Text(verbatim: songCountText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: accessibilityText))
    }

    /// The text VoiceOver reads.
    private var accessibilityText: String {
        var text = playlist.name + ", " + songCountText
        if let failure {
            text += ", " + failure
        }
        return text
    }

    /// The song count line.
    private var songCountText: String {
        String(localized: "\(playlist.songCount) songs", bundle: #bundle)
    }
}

/// A round badge drawn on a cover: a yellow circle with a contrasting symbol.
struct CoverBadge: View {
    /// The SF Symbol drawn in the badge.
    let systemImage: String

    /// The badge.
    var body: some View {
        Image(systemName: systemImage)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.hsOnAccent)
            .frame(width: 28, height: 28)
            .background(Circle().fill(Color.hsRunning))
            .padding(8)
            // Covers do not grow with the text, so the badge on them does not either.
            .dynamicTypeSize(.large)
            .accessibilityHidden(true)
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
            .contentMargins(.vertical, 0, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
        }
    }
}

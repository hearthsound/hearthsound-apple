// SPDX-License-Identifier: MPL-2.0
// GenreCard: the cloud art, rounded card and grid of the genre stations.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The color palettes of the genre cards.
enum GenrePalette {
    /// The sRGB colors of each palette, base color first.
    private static let palettes: [[UInt32]] = [
        [0x9E1326, 0xD93442, 0xD55107, 0xB1165B, 0xC16907],
        [0x941862, 0xCB378C, 0xD74F1F, 0x7D3AB7, 0xD1535E],
        [0x8D1E72, 0xC33CA0, 0xD44673, 0x8636AF, 0xD25450],
        [0x722F9A, 0xA04FD2, 0xC44DA3, 0x5E48C8, 0xCC527F],
        [0x4841AF, 0x6A64ED, 0xB554BC, 0x005DCA, 0xC65491],
        [0x5F38A7, 0x8859E3, 0x0B84E1, 0x952D9D, 0x0093AB],
        [0x005990, 0x0C82CB, 0x1191A8, 0x3C53CD, 0x099791],
        [0x0A6262, 0x008E8E, 0x118DBD, 0x017460, 0x3683E0],
        [0x0A644E, 0x009171, 0x8368E4, 0x0D7176, 0x0689D7],
        [0x036639, 0x039454, 0x139682, 0x0F7904, 0x15959B],
        [0x1E6704, 0x2C9401, 0x778D00, 0x0C7554, 0x14978B],
        [0x9E1614, 0xD9372F, 0xCF4887, 0xB51446, 0xCC6004],
        [0x873D02, 0xC05B08, 0xB47003, 0xB71C0E, 0xD15264],
        [0x813D44, 0xB35E67, 0xB36E4E, 0x8A4A76, 0xAF6C81],
        [0x335784, 0x517EB6, 0x7C7AB6, 0x1C6B91, 0x9276A7],
        [0x941862, 0xCB378C, 0x8368E4, 0x952D9D, 0x1F86DE],
    ]

    /// The colors of one palette.
    ///
    /// - Parameter index: The palette index, as `GenreArt` picks it.
    /// - Returns: The five sRGB colors, base color first.
    static func colors(for index: Int) -> [Color] {
        palettes[index].map { value in
            Color(
                .sRGB,
                red: Double((value >> 16) & 0xFF) / 255,
                green: Double((value >> 8) & 0xFF) / 255,
                blue: Double(value & 0xFF) / 255
            )
        }
    }
}

/// The artwork of a genre card: a base color with soft radial clouds.
struct GenreArtwork: View {
    /// The palette and clouds of the genre.
    let art: GenreArt

    /// The artwork.
    var body: some View {
        Canvas(opaque: true) { context, size in
            let rect = CGRect(origin: .zero, size: size)
            let colors = GenrePalette.colors(for: art.palette)
            context.fill(Path(rect), with: .color(colors[0]))
            for cloud in art.clouds {
                let color = colors[cloud.color]
                let stops = (0...10).map { step -> Gradient.Stop in
                    let t = Double(step) / 10
                    let opacity = 0.92 * (exp(-4.5 * t * t) - exp(-4.5)) / (1 - exp(-4.5))
                    return Gradient.Stop(color: color.opacity(opacity), location: t)
                }
                context.fill(
                    Path(rect),
                    with: .radialGradient(
                        Gradient(stops: stops),
                        center: CGPoint(x: cloud.x * size.width, y: cloud.y * size.height),
                        startRadius: 0,
                        endRadius: cloud.radius * 1.35 * size.width
                    )
                )
            }
        }
        .accessibilityHidden(true)
    }
}

/// A genre card: cloud art named for the genre, its title centered over it and
/// its state or failure at the bottom.
struct GenreCard: View {
    /// The signed-in session.
    let session: SessionModel
    /// The title shown on the card.
    let title: String
    /// The server genre the card starts.
    let genre: Genre

    /// The card.
    var body: some View {
        let seed = StationSeed.foldedGenre(genre.name)
        let state = StationState(seed: seed, title: title, session: session)
        let station = Station(seed: seed, title: title)
        Button {
            Task { await session.stations.toggle(station) }
        } label: {
            GenreArtwork(art: GenreArt(name: genre.name))
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    GenreTitle(title: title)
                }
                .overlay(alignment: .bottomTrailing) {
                    if state.failure == nil {
                        StationStateOverlay(state: state, isCompact: true)
                            .padding(8)
                    }
                }
                .overlay(alignment: .bottom) {
                    failureStrip(state)
                }
                .clipShape(.rect(cornerRadius: ArtworkView.cornerRadius(side: nil)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!session.isServerReachable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: state.accessibilityText))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("genre.\(seed.key)")
    }

    /// The strip along the bottom edge when the station failed to start.
    ///
    /// - Parameter state: The station state.
    /// - Returns: The strip, when there is a failure.
    @ViewBuilder
    private func failureStrip(_ state: StationState) -> some View {
        if let failure = state.failure {
            Text(verbatim: failure)
                .font(.caption)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity)
                .background(.black.opacity(0.55))
                .accessibilityHidden(true)
        }
    }
}

/// The genre name centered on a card, in the largest size at which its longest
/// word fits without breaking.
private struct GenreTitle: View {
    /// The title.
    let title: String

    /// The title in the first size that fits.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            candidate(.title)
            candidate(.title2)
            candidate(.title3)
            candidate(.headline)
            candidate(.subheadline)
            candidate(.caption)
        }
        .padding(.horizontal, 12)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityHidden(true)
    }

    /// One size candidate: every piece of the title sets the width and the
    /// whole title is drawn over them.
    ///
    /// - Parameter font: The font to try.
    /// - Returns: The candidate.
    private func candidate(_ font: Font) -> some View {
        ZStack {
            ForEach(pieces.indices, id: \.self) { index in
                Text(verbatim: pieces[index])
                    .font(font)
                    .fontWeight(.bold)
                    .lineLimit(1)
            }
        }
        .hidden()
        .frame(maxWidth: .infinity)
        .overlay {
            Text(verbatim: title)
                .font(font)
                .fontWeight(.bold)
                .lineLimit(3)
                .minimumScaleFactor(0.7)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.18), radius: 5, y: 1)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The pieces of the title that cannot break across lines: words split at
    /// spaces, with a hyphen or slash ending the piece before it.
    private var pieces: [String] {
        var result: [String] = [""]
        for character in title {
            if character == " " {
                result.append("")
            } else {
                result[result.count - 1].append(character)
                if character == "-" || character == "/" {
                    result.append("")
                }
            }
        }
        return result.filter { !$0.isEmpty }
    }
}

/// A grid of genre cards: two columns on a phone, more with width.
struct GenreGrid: View {
    /// The signed-in session.
    let session: SessionModel
    /// The cards to show.
    let cards: [TopGenre]

    /// The grid.
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 16)], spacing: 16) {
            ForEach(cards, id: \.genre.name) { card in
                GenreCard(session: session, title: card.title, genre: card.genre)
            }
        }
        .padding(.horizontal, 16)
    }
}

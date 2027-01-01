// SPDX-License-Identifier: MPL-2.0
// GenreCard: the cloud art, rounded card and grid of the genre stations.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The color palettes of the genre cards.
enum GenrePalette {
    /// The six-digit hex colors of each palette, base color first.
    private static let hexes: [[String]] = [
        ["9E1326", "D93442", "D55107", "B1165B", "C16907"],
        ["941862", "CB378C", "D74F1F", "7D3AB7", "D1535E"],
        ["8D1E72", "C33CA0", "D44673", "8636AF", "D25450"],
        ["722F9A", "A04FD2", "C44DA3", "5E48C8", "CC527F"],
        ["4841AF", "6A64ED", "B554BC", "005DCA", "C65491"],
        ["5F38A7", "8859E3", "0B84E1", "952D9D", "0093AB"],
        ["005990", "0C82CB", "1191A8", "3C53CD", "099791"],
        ["0A6262", "008E8E", "118DBD", "017460", "3683E0"],
        ["0A644E", "009171", "8368E4", "0D7176", "0689D7"],
        ["036639", "039454", "139682", "0F7904", "15959B"],
        ["1E6704", "2C9401", "778D00", "0C7554", "14978B"],
        ["9E1614", "D9372F", "CF4887", "B51446", "CC6004"],
        ["873D02", "C05B08", "B47003", "B71C0E", "D15264"],
        ["813D44", "B35E67", "B36E4E", "8A4A76", "AF6C81"],
        ["335784", "517EB6", "7C7AB6", "1C6B91", "9276A7"],
        ["941862", "CB378C", "8368E4", "952D9D", "1F86DE"],
    ]

    /// The colors of one palette.
    ///
    /// - Parameter index: The palette index.
    /// - Returns: The five sRGB colors, base color first.
    static func colors(for index: Int) -> [Color] {
        let clamped = min(max(index, 0), hexes.count - 1)
        return hexes[clamped].map(color(hex:))
    }

    /// Creates an sRGB color from a six-digit hex string.
    ///
    /// - Parameter hex: The six-digit hex string.
    /// - Returns: The color, or black for an unreadable value.
    private static func color(hex: String) -> Color {
        let value = UInt64(hex, radix: 16) ?? 0
        return Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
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
                let color = colors[min(max(cloud.color, 0), colors.count - 1)]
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
                    stateMark(state)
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

    /// The circle shown in the corner while the station starts or plays.
    ///
    /// - Parameter state: The station state.
    /// - Returns: The mark, when one applies.
    @ViewBuilder
    private func stateMark(_ state: StationState) -> some View {
        if state.failure == nil {
            if state.isStarting {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(.black.opacity(0.45)))
                    .padding(8)
                    .accessibilityHidden(true)
            } else if state.isPlaying {
                Image(systemName: "waveform")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(.black.opacity(0.45)))
                    .padding(8)
                    .accessibilityHidden(true)
            }
        }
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

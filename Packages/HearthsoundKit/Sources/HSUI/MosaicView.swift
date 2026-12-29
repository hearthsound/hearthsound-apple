// SPDX-License-Identifier: MPL-2.0
// MosaicView: a playlist's cover mosaic from the cover ids the server names.
import Foundation
import HSScreens
import SwiftUI

/// A playlist's cover mosaic, from the cover ids the server names.
///
/// Four or more covers draw as a 2x2 grid of the first four. Two or three draw
/// the first cover alone. None draws a music-list placeholder.
struct MosaicView: View {
    /// The cover client ids: album ids, or track ids for tracks with no album.
    let covers: [String]
    /// The artwork loader.
    let loader: ArtworkLoader
    /// The pixel size requested from the server.
    let pixelSize: Int
    /// The side length in points, or nil to fill the proposed width as a square.
    let side: CGFloat?
    /// Whether the whole mosaic is clipped to a circle.
    let isCircle: Bool

    /// Creates a playlist mosaic.
    ///
    /// - Parameters:
    ///   - covers: The cover client ids.
    ///   - loader: The artwork loader.
    ///   - pixelSize: The pixel size requested from the server.
    ///   - side: The side length in points, or nil to fill the width as a square.
    ///   - isCircle: Whether the mosaic is clipped to a circle.
    init(
        covers: [String],
        loader: ArtworkLoader,
        pixelSize: Int = 300,
        side: CGFloat? = nil,
        isCircle: Bool = false
    ) {
        self.covers = covers
        self.loader = loader
        self.pixelSize = pixelSize
        self.side = side
        self.isCircle = isCircle
    }

    /// The mosaic, a single cover, or the placeholder.
    var body: some View {
        Group {
            if covers.count >= 4 {
                mosaic
            } else if let first = covers.first {
                ArtworkView(
                    id: first,
                    symbol: "music.note",
                    loader: loader,
                    pixelSize: pixelSize,
                    side: side,
                    isCircle: isCircle
                )
            } else {
                ArtworkView(
                    id: nil,
                    symbol: "music.note.list",
                    loader: loader,
                    pixelSize: pixelSize,
                    side: side,
                    isCircle: isCircle
                )
            }
        }
    }

    /// The first four covers as a 2x2 grid.
    private var mosaic: some View {
        GeometryReader { proxy in
            let extent = min(proxy.size.width, proxy.size.height)
            let tile = max((extent - 1) / 2, 0)
            VStack(spacing: 1) {
                HStack(spacing: 1) {
                    tileView(0, side: tile)
                    tileView(1, side: tile)
                }
                HStack(spacing: 1) {
                    tileView(2, side: tile)
                    tileView(3, side: tile)
                }
            }
        }
        .modifier(MosaicSquare(side: side))
        .clipShape(isCircle ? AnyShape(Circle()) : AnyShape(.rect(cornerRadius: 4)))
    }

    /// One cover tile of the mosaic.
    private func tileView(_ index: Int, side: CGFloat) -> some View {
        ArtworkView(
            id: covers[index],
            symbol: "music.note",
            loader: loader,
            pixelSize: pixelSize,
            side: side
        )
    }
}

/// Keeps the mosaic square: a fixed side, or the proposed width.
private struct MosaicSquare: ViewModifier {
    let side: CGFloat?

    /// The square mosaic.
    @ViewBuilder
    func body(content: Content) -> some View {
        if let side {
            content.frame(width: side, height: side)
        } else {
            content.aspectRatio(1, contentMode: .fit)
        }
    }
}

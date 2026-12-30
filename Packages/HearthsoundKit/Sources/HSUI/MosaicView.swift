// SPDX-License-Identifier: MPL-2.0
// MosaicView: a playlist's cover mosaic from the cover ids the server names.
import Foundation
import HSScreens
import SwiftUI

/// A playlist's cover mosaic, from the cover ids the server names.
///
/// Tiles sit edge to edge and only the whole mosaic is rounded. One cover
/// fills the square. Two sit side by side. Three put the first in a tall left
/// half above a stack of two on the right. Four or more draw a 2x2 grid of the
/// first four. A cover with no image is dropped and the next takes its place;
/// none draws a music-list placeholder.
struct MosaicView: View {
    /// The cover client ids: album ids, or track ids for tracks with no album.
    let covers: [String]
    /// The artwork loader.
    let loader: ArtworkLoader
    /// The pixel size requested from the server.
    let pixelSize: Int
    /// The side length in points, or nil to fill the proposed width as a square.
    let side: CGFloat?

    @State private var missing: Set<String> = []

    /// Creates a playlist mosaic.
    ///
    /// - Parameters:
    ///   - covers: The cover client ids.
    ///   - loader: The artwork loader.
    ///   - pixelSize: The pixel size requested from the server.
    ///   - side: The side length in points, or nil to fill the width as a square.
    init(
        covers: [String],
        loader: ArtworkLoader,
        pixelSize: Int = 300,
        side: CGFloat? = nil
    ) {
        self.covers = covers
        self.loader = loader
        self.pixelSize = pixelSize
        self.side = side
    }

    /// The mosaic, a single cover, or the placeholder.
    var body: some View {
        let ids = shown
        Group {
            switch ids.count {
            case 0:
                ArtworkImage(id: nil, symbol: "music.note.list", loader: loader, pixelSize: pixelSize)
            case 1:
                tile(ids[0])
            case 2:
                HStack(spacing: 0) {
                    tile(ids[0])
                    tile(ids[1])
                }
            case 3:
                HStack(spacing: 0) {
                    tile(ids[0])
                    VStack(spacing: 0) {
                        tile(ids[1])
                        tile(ids[2])
                    }
                }
            default:
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        tile(ids[0])
                        tile(ids[2])
                    }
                    VStack(spacing: 0) {
                        tile(ids[1])
                        tile(ids[3])
                    }
                }
            }
        }
        .modifier(ArtworkSquare(side: side))
        .clipShape(.rect(cornerRadius: ArtworkView.cornerRadius(side: side)))
    }

    /// The first four covers that are non-empty and still have an image.
    private var shown: [String] {
        Array(covers.lazy.filter { !$0.isEmpty && !missing.contains($0) }.prefix(4))
    }

    /// One cover tile, reporting when the server has no image for it.
    ///
    /// - Parameter id: The cover client id.
    /// - Returns: The tile.
    private func tile(_ id: String) -> some View {
        ArtworkImage(id: id, symbol: "music.note", loader: loader, pixelSize: pixelSize) {
            _ = missing.insert(id)
        }
    }
}

// SPDX-License-Identifier: MPL-2.0
// ArtworkView: shows a song's artwork or a music-note placeholder.
import Foundation
import HSModel
import HSScreens
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Shows a song's artwork, loaded from the artwork loader, or a placeholder
/// while loading, when the song has no image, or when loading fails.
struct ArtworkView: View {
    /// The song whose artwork is shown.
    let song: Song
    /// The loader fetching the image bytes.
    let loader: ArtworkLoader
    /// The pixel size requested from the server.
    let pixelSize: Int
    /// The side length of the square view in points.
    let pointSize: CGFloat

    @State private var imageData: Data?
    @State private var loadedID: String?

    /// Creates an artwork view for a song.
    ///
    /// - Parameters:
    ///   - song: The song whose artwork is shown.
    ///   - loader: The loader fetching the image bytes.
    ///   - pixelSize: The pixel size requested from the server.
    ///   - pointSize: The side length of the square view in points.
    init(song: Song, loader: ArtworkLoader, pixelSize: Int = 96, pointSize: CGFloat) {
        self.song = song
        self.loader = loader
        self.pixelSize = pixelSize
        self.pointSize = pointSize
        _imageData = State(initialValue: nil)
    }

    /// The artwork image or its placeholder, clipped to a square.
    var body: some View {
        Group {
            #if canImport(UIKit)
            if loadedID == song.id, let imageData, let image = UIImage(data: imageData) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
            }
            #else
            placeholder
            #endif
        }
        .frame(width: pointSize, height: pointSize)
        .clipShape(.rect(cornerRadius: 4))
        .task(id: song.id) {
            guard song.hasImage else {
                imageData = nil
                loadedID = nil
                return
            }
            let loaded = await loader.image(for: song.id, size: pixelSize)
            if Task.isCancelled { return }
            imageData = loaded
            loadedID = song.id
        }
        .accessibilityHidden(true)
    }

    /// The placeholder shown when no artwork bytes are available.
    private var placeholder: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            Image(systemName: "music.note")
                .foregroundStyle(.secondary)
        }
    }
}

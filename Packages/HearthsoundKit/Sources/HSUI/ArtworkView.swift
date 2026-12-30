// SPDX-License-Identifier: MPL-2.0
// ArtworkView: shows an entity's artwork or a placeholder, decoding off the main thread.
import Foundation
import HSScreens
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The decoded-image cache shared by all artwork views.
private final class DecodedArtworkCache: @unchecked Sendable {
    /// The shared cache.
    static let shared = DecodedArtworkCache()

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 100 * 1024 * 1024
        return cache
    }()

    /// Returns the decoded image of one id and size, when cached.
    func image(for key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    /// Stores one decoded image under its id and size.
    func insert(_ image: UIImage, for key: String) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height }
            ?? Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }
}

#if canImport(UIKit)
/// A decoded image passed back from the off-main decode task.
private struct DecodedImage: @unchecked Sendable {
    let image: UIImage?
}
#endif

/// One artwork image or its placeholder, filling the frame it is given, with
/// no corners of its own.
///
/// Callers shape and clip it. A mosaic uses it directly so that only the whole
/// mosaic carries corners.
struct ArtworkImage: View {
    /// The entity id the server holds the image under, or nil for a placeholder.
    let id: String?
    /// The SF Symbol shown when there is no image.
    let symbol: String
    /// The loader fetching the image bytes.
    let loader: ArtworkLoader
    /// The pixel size requested from the server.
    let pixelSize: Int
    /// Called once when the server answers that the entity has no image.
    var onMissing: (() -> Void)?

    @State private var image: UIImage?
    @State private var loadedID: String?

    /// Creates an artwork image.
    ///
    /// A cached image for the same id and size shows at once.
    ///
    /// - Parameters:
    ///   - id: The entity id the server holds the image under, or nil.
    ///   - symbol: The SF Symbol shown when there is no image.
    ///   - loader: The loader fetching the image bytes.
    ///   - pixelSize: The pixel size requested from the server.
    ///   - onMissing: Called once when the server answers that the entity has no image.
    init(
        id: String?,
        symbol: String,
        loader: ArtworkLoader,
        pixelSize: Int,
        onMissing: (() -> Void)? = nil
    ) {
        self.id = id
        self.symbol = symbol
        self.loader = loader
        self.pixelSize = pixelSize
        self.onMissing = onMissing
        let cached = id.flatMap { current in
            DecodedArtworkCache.shared.image(for: "\(current)-\(pixelSize)")
        }
        _image = State(initialValue: cached)
        _loadedID = State(initialValue: cached == nil ? nil : id)
    }

    /// The image or placeholder, filling the proposed frame.
    var body: some View {
        Color.clear
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        Rectangle().fill(.quaternary)
                        Image(systemName: symbol)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .task(id: id) {
                await load()
            }
            .accessibilityHidden(true)
    }

    /// Loads the image when it is not cached, waiting a short moment so rows
    /// flung past do not start a fetch.
    private func load() async {
        guard let id else {
            image = nil
            loadedID = nil
            return
        }
        if loadedID == id { return }
        let cacheKey = "\(id)-\(pixelSize)"
        if let cached = DecodedArtworkCache.shared.image(for: cacheKey) {
            image = cached
            loadedID = id
            return
        }
        do {
            try await Task.sleep(for: .milliseconds(80))
        } catch {
            return
        }
        let result = await loader.load(for: id, size: pixelSize)
        guard !Task.isCancelled else { return }
        let bytes: Data
        switch result {
        case .image(let data):
            bytes = data
        case .missing:
            image = nil
            loadedID = id
            onMissing?()
            return
        case .failed:
            // Leave loadedID unset so the view asks again when it reappears.
            image = nil
            return
        }
        let decodeTask = Task.detached(priority: .userInitiated) {
            guard let source = UIImage(data: bytes) else {
                return DecodedImage(image: nil)
            }
            return DecodedImage(image: await source.byPreparingForDisplay())
        }
        let decoded = await decodeTask.value.image
        guard !Task.isCancelled else { return }
        if let decoded {
            DecodedArtworkCache.shared.insert(decoded, for: cacheKey)
        }
        image = decoded
        loadedID = id
    }
}

/// Shows an entity's artwork, loaded from the artwork loader, or a placeholder
/// while loading, when the entity has no image, or when loading fails.
struct ArtworkView: View {
    /// The entity id the server holds the image under, or nil for a placeholder.
    let id: String?
    /// The SF Symbol shown when there is no image.
    let symbol: String
    /// The loader fetching the image bytes.
    let loader: ArtworkLoader
    /// The pixel size requested from the server.
    let pixelSize: Int
    /// The side length in points, or nil to fill the proposed width as a square.
    let side: CGFloat?
    /// Whether the image is clipped to a circle.
    let isCircle: Bool

    /// Creates an artwork view.
    ///
    /// A cached image for the same id and size shows at once.
    ///
    /// - Parameters:
    ///   - id: The entity id the server holds the image under, or nil.
    ///   - symbol: The SF Symbol shown when there is no image.
    ///   - loader: The loader fetching the image bytes.
    ///   - pixelSize: The pixel size requested from the server.
    ///   - side: The side length in points, or nil to fill the width as a square.
    ///   - isCircle: Whether the image is clipped to a circle.
    init(
        id: String?,
        symbol: String,
        loader: ArtworkLoader,
        pixelSize: Int,
        side: CGFloat?,
        isCircle: Bool = false
    ) {
        self.id = id
        self.symbol = symbol
        self.loader = loader
        self.pixelSize = pixelSize
        self.side = side
        self.isCircle = isCircle
    }

    /// The image or placeholder, shaped and clipped.
    var body: some View {
        ArtworkImage(id: id, symbol: symbol, loader: loader, pixelSize: pixelSize)
            .modifier(ArtworkSquare(side: side))
            .clipShape(
                isCircle
                    ? AnyShape(Circle())
                    : AnyShape(.rect(cornerRadius: Self.cornerRadius(side: side)))
            )
    }

    /// The corner radius for artwork with the given side length.
    ///
    /// Small artwork, the rows, the mini player and the top result, takes 6 points;
    /// cards, pages and the player take 10.
    ///
    /// - Parameter side: The side length in points, or nil for fluid width.
    /// - Returns: The corner radius in points.
    static func cornerRadius(side: CGFloat?) -> CGFloat {
        if let side, side <= 60 { return 6 }
        return 10
    }
}

/// Keeps the artwork square: a fixed side, or the proposed width.
struct ArtworkSquare: ViewModifier {
    let side: CGFloat?

    /// The square content.
    @ViewBuilder
    func body(content: Content) -> some View {
        if let side {
            content.frame(width: side, height: side)
        } else {
            content.aspectRatio(1, contentMode: .fit)
        }
    }
}

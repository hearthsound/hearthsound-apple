// SPDX-License-Identifier: MPL-2.0
// SampleCovers: generated cover images stored where ArtworkLoader reads them, so previews show covers without a server.
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Cover images for the sample albums, artists and songs.
///
/// Each cover is a diagonal gradient from a fixed pair chosen by the id, with a white ring in the middle so that wrong
/// cropping is visible at a glance. The images are drawn once per process and written under the cache names
/// `ArtworkLoader` reads: `<id>-96`, `<id>-300` and `<id>-600`.
enum SampleCovers {
    /// The ids that have a cover: albums, artists and songs without an album.
    static let ids: [String] =
        (1...12).map { "al_\($0)" }
        + (1...9).map { "ar_\($0)" }
        + (1...12).map { "tr_\($0)" }

    /// The sizes `ArtworkLoader` asks for.
    static let sizes = [96, 300, 600]

    #if canImport(UIKit)
    /// A device RGB color built from components, for the generated covers only.
    ///
    /// - Parameters:
    ///   - red: The red component, from 0 to 1.
    ///   - green: The green component, from 0 to 1.
    ///   - blue: The blue component, from 0 to 1.
    ///   - alpha: The alpha component, from 0 to 1.
    /// - Returns: The color.
    private static func shade(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [red, green, blue, alpha])
            ?? CGColor(gray: 0.5, alpha: 1)
    }

    /// The gradient pairs, in a fixed order.
    private static let pairs: [(start: CGColor, end: CGColor)] = [
        (shade(0.93, 0.45, 0.32), shade(0.55, 0.16, 0.30)),
        (shade(0.98, 0.76, 0.28), shade(0.85, 0.36, 0.16)),
        (shade(0.45, 0.78, 0.52), shade(0.10, 0.42, 0.36)),
        (shade(0.30, 0.70, 0.86), shade(0.13, 0.30, 0.62)),
        (shade(0.48, 0.45, 0.86), shade(0.25, 0.16, 0.55)),
        (shade(0.88, 0.42, 0.70), shade(0.45, 0.12, 0.48)),
        (shade(0.56, 0.54, 0.50), shade(0.20, 0.20, 0.22)),
        (shade(0.36, 0.80, 0.76), shade(0.08, 0.36, 0.48)),
    ]

    /// The PNG bytes of every cover at every size, drawn once.
    private static let pngs: [String: [Int: Data]] = {
        var result: [String: [Int: Data]] = [:]
        for id in ids {
            var bySize: [Int: Data] = [:]
            for size in sizes {
                bySize[size] = draw(id: id, size: size)
            }
            result[id] = bySize
        }
        return result
    }()

    /// Draws one cover: a diagonal gradient and a centered white ring.
    ///
    /// - Parameters:
    ///   - id: The cover's id, which picks the gradient pair.
    ///   - size: The side length in pixels.
    /// - Returns: The PNG bytes.
    private static func draw(id: String, size: Int) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        let image = renderer.image { context in
            let pick = id.utf8.reduce(0) { ($0 + Int($1)) % pairs.count }
            let pair = pairs[pick]
            let colors = [pair.start, pair.end] as CFArray
            let space = CGColorSpaceCreateDeviceRGB()
            if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: size, y: size),
                    options: []
                )
            }
            let side = CGFloat(size)
            let ring = side * 0.28
            context.cgContext.setStrokeColor(shade(1, 1, 1))
            context.cgContext.setLineWidth(max(2, side * 0.04))
            context.cgContext.strokeEllipse(
                in: CGRect(x: (side - ring) / 2, y: (side - ring) / 2, width: ring, height: ring)
            )
        }
        return image.pngData()
    }
    #endif

    /// Writes every cover under the names `ArtworkLoader` reads.
    ///
    /// - Parameter directory: The image cache directory of the preview account.
    static func store(in directory: URL) {
        #if canImport(UIKit)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (id, bySize) in pngs {
            for (size, data) in bySize {
                try? data.write(to: directory.appendingPathComponent("\(id)-\(size)"), options: .atomic)
            }
        }
        #endif
    }
}

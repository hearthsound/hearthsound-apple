// SPDX-License-Identifier: MPL-2.0
// GenreArt: the palette and cloud shapes of one genre card, chosen by a fixed hash of its name.
import Foundation

/// The palette and cloud shapes of one genre card.
///
/// The hash is written out because Swift's `Hasher` changes on every launch,
/// so the same genre always gets the same palette and clouds.
package struct GenreArt: Equatable, Sendable {
    /// One cloud drawn over the card's base color.
    package struct Cloud: Equatable, Sendable {
        /// The cloud's center across the card, from 0 to 1 with a little slack.
        package let x: Double
        /// The cloud's center down the card, from 0 to 1 with a little slack.
        package let y: Double
        /// The cloud's radius as a fraction of the card's side.
        package let radius: Double
        /// Which palette color beyond the base the cloud uses, 1 to 4.
        package let color: Int

        /// Creates a cloud.
        ///
        /// - Parameters:
        ///   - x: The cloud's center across the card.
        ///   - y: The cloud's center down the card.
        ///   - radius: The cloud's radius as a fraction of the card's side.
        ///   - color: The palette color beyond the base.
        init(x: Double, y: Double, radius: Double, color: Int) {
            self.x = x
            self.y = y
            self.radius = radius
            self.color = color
        }
    }

    /// How many palettes the genre cards draw from.
    package static let paletteCount = 16
    /// The palette index.
    package let palette: Int
    /// The seven clouds drawn over the base color, in draw order.
    package let clouds: [Cloud]

    /// Picks the palette and clouds for a genre name.
    ///
    /// - Parameter name: The server genre name.
    package init(name: String) {
        // FNV-1a over a fixed prefix that spreads the common genres evenly over the palettes.
        let hash = ("33669:" + name.lowercased()).utf8.reduce(UInt64(0xcbf29ce484222325)) { partial, byte in
            (partial ^ UInt64(byte)) &* 0x100000001b3
        }
        var random = SplitMix64(state: hash)
        palette = Int(random.next() % UInt64(Self.paletteCount))
        var clouds: [Cloud] = []
        for index in 0..<7 {
            var best = (x: 0.0, y: 0.0)
            var bestDistance = -1.0
            // The candidate farthest from the clouds placed so far.
            for _ in 0..<4 {
                let x = random.unit() * 1.1 - 0.05
                let y = random.unit() * 1.1 - 0.05
                let distance = clouds.map { hypot($0.x - x, $0.y - y) }.min() ?? 1
                if distance > bestDistance {
                    bestDistance = distance
                    best = (x, y)
                }
            }
            clouds.append(Cloud(
                x: best.x,
                y: best.y,
                radius: 0.42 + random.unit() * 0.33,
                color: 1 + index % 4
            ))
        }
        self.clouds = clouds
    }
}

/// The SplitMix64 generator used to derive genre art.
private struct SplitMix64 {
    private var state: UInt64

    /// Creates a generator with the given seed.
    ///
    /// - Parameter state: The seed.
    init(state: UInt64) {
        self.state = state
    }

    /// Advances the generator and returns its next value.
    ///
    /// - Returns: The next 64-bit value.
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    /// Returns a value between 0 and 1.
    ///
    /// - Returns: The next unit value.
    mutating func unit() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}

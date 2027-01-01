// SPDX-License-Identifier: MPL-2.0
// GenreArtTests: the fixed palette and clouds of a genre name.
import Foundation
import HSModel
import Testing

@Suite("GenreArt")
struct GenreArtTests {
    /// Checks the known values for "rock".
    @Test func rockArt() throws {
        let art = GenreArt(name: "rock")
        #expect(art.palette == 13)
        #expect(art.clouds.count == 7)
        let cloud = try #require(art.clouds.first)
        #expect(abs(cloud.x - 0.6550) < 0.0001)
        #expect(abs(cloud.y - 0.9728) < 0.0001)
        #expect(abs(cloud.radius - 0.5182) < 0.0001)
        #expect(cloud.color == 1)
    }

    /// Checks the known values for "r&b".
    @Test func rhythmAndBluesArt() throws {
        let art = GenreArt(name: "r&b")
        #expect(art.palette == 12)
        let cloud = try #require(art.clouds.first)
        #expect(abs(cloud.x - 0.7943) < 0.0001)
        #expect(abs(cloud.y - 0.2970) < 0.0001)
        #expect(abs(cloud.radius - 0.6762) < 0.0001)
        #expect(cloud.color == 1)
    }

    /// Checks the name is case-insensitive.
    @Test func caseDoesNotMatter() {
        #expect(GenreArt(name: "Rock") == GenreArt(name: "rock"))
    }
}

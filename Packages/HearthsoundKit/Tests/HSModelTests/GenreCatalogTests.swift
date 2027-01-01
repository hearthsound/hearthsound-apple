// SPDX-License-Identifier: MPL-2.0
// GenreCatalogTests: top-level genre selection, ordering and titles.
import Foundation
import HSModel
import Testing

@Suite("GenreCatalog")
struct GenreCatalogTests {
    /// Checks one entry backs the server genre with the most songs.
    @Test func entryPicksTheBiggestGenre() {
        let cards = GenreCatalog.topLevel(in: [
            Genre(name: "hip hop", songCount: 50),
            Genre(name: "rap", songCount: 80),
        ])
        #expect(cards.count == 1)
        #expect(cards.first?.title == "Hip-Hop")
        #expect(cards.first?.genre.name == "rap")
    }

    /// Checks a tag that is not a top-level genre is left out.
    @Test func unknownGenreIsLeftOut() {
        let cards = GenreCatalog.topLevel(in: [
            Genre(name: "art pop", songCount: 40),
            Genre(name: "rock", songCount: 10),
        ])
        #expect(cards.map(\.title) == ["Rock"])
    }

    /// Checks cards are ordered by song count, highest first.
    @Test func orderedBySongCount() {
        let cards = GenreCatalog.topLevel(in: [
            Genre(name: "jazz", songCount: 30),
            Genre(name: "rock", songCount: 90),
            Genre(name: "pop", songCount: 60),
        ])
        #expect(cards.map(\.title) == ["Rock", "Pop", "Jazz"])
    }

    /// Checks a library with no catalog names falls back to the 12 largest genres.
    @Test func unknownLibraryFallsBackToTwelveLargest() {
        let genres = (1...15).map { Genre(name: "tag \($0)", songCount: $0) }
        let cards = GenreCatalog.topLevel(in: genres)
        #expect(cards.count == 12)
        #expect(cards.first?.genre.songCount == 15)
        #expect(cards.last?.genre.songCount == 4)
    }

    /// Checks titles follow the server rule.
    @Test func titles() {
        #expect(GenreCatalog.title(for: "r&b") == "R&B")
        #expect(GenreCatalog.title(for: "k-pop") == "K-Pop")
        #expect(GenreCatalog.title(for: "indie rock") == "Indie Rock")
        #expect(GenreCatalog.title(for: "hip-hop") == "Hip-Hop")
        #expect(GenreCatalog.title(for: "drum and bass") == "Drum And Bass")
        #expect(GenreCatalog.title(for: "") == "")
    }
}

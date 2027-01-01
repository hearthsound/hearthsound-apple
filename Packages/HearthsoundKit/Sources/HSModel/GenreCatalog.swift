// SPDX-License-Identifier: MPL-2.0
// GenreCatalog: the common top-level genres and the display titles of genre names.
import Foundation

/// One top-level genre card: the title to show and the server genre behind it.
package struct TopGenre: Hashable, Sendable {
    /// The title shown on the card.
    package let title: String
    /// The server genre the card starts.
    package let genre: Genre

    /// Creates a top-level genre card.
    ///
    /// - Parameters:
    ///   - title: The title shown on the card.
    ///   - genre: The server genre the card starts.
    package init(title: String, genre: Genre) {
        self.title = title
        self.genre = genre
    }
}

/// The common top-level genres, the server names they cover and the display
/// titles of genre names.
package enum GenreCatalog {
    /// One catalog entry: the title shown and the names the server may store.
    private struct Entry {
        let title: String
        let names: [String]
    }

    /// The top-level genres in the order the mockup lists them.
    private static let entries: [Entry] = [
        Entry(title: "Rock", names: ["rock"]),
        Entry(title: "Pop", names: ["pop"]),
        Entry(title: "Alternative", names: ["alternative", "alternative rock", "alt rock"]),
        Entry(title: "Electronic", names: ["electronic", "electronica", "electronic music"]),
        Entry(title: "Indie", names: ["indie", "indie rock"]),
        Entry(title: "Hip-Hop", names: ["hip hop", "hip-hop", "hiphop", "rap", "hip-hop/rap"]),
        Entry(title: "Folk", names: ["folk"]),
        Entry(title: "Jazz", names: ["jazz"]),
        Entry(title: "Metal", names: ["metal", "heavy metal"]),
        Entry(title: "Singer-Songwriter", names: ["singer-songwriter", "singer/songwriter", "singer songwriter"]),
        Entry(title: "R&B", names: ["r&b", "rnb", "rhythm and blues", "rhythm & blues", "r&b/soul"]),
        Entry(title: "Soul", names: ["soul"]),
        Entry(title: "Punk", names: ["punk", "punk rock"]),
        Entry(title: "Ambient", names: ["ambient"]),
        Entry(title: "Classical", names: ["classical", "classical music"]),
        Entry(title: "Country", names: ["country"]),
        Entry(title: "Blues", names: ["blues"]),
        Entry(title: "Funk", names: ["funk"]),
        Entry(title: "Dance", names: ["dance", "edm"]),
        Entry(title: "Latin", names: ["latin", "latin music"]),
        Entry(title: "Reggae", names: ["reggae"]),
        Entry(title: "Soundtrack", names: ["soundtrack", "film score", "score"]),
        Entry(title: "Experimental", names: ["experimental"]),
        Entry(title: "World", names: ["world", "world music"]),
        Entry(title: "Gospel", names: ["gospel", "christian"]),
        Entry(title: "New Age", names: ["new age"]),
        Entry(title: "K-Pop", names: ["k-pop", "kpop"]),
        Entry(title: "Children's", names: ["children's music", "children's", "childrens", "kids"]),
    ]

    /// The top-level genres the server holds, each backed by the server genre
    /// of that entry with the most songs, sorted by song count and then title.
    ///
    /// When no entry matches any server genre, the 12 server genres with the
    /// most songs are returned instead, so a library with unusual tags keeps
    /// its section.
    ///
    /// - Parameter genres: The genres the server holds.
    /// - Returns: The cards to show.
    package static func topLevel(in genres: [Genre]) -> [TopGenre] {
        var byName: [String: Genre] = [:]
        for genre in genres {
            let key = genre.name.lowercased()
            if let existing = byName[key], existing.songCount >= genre.songCount {
                continue
            }
            byName[key] = genre
        }
        var cards: [TopGenre] = []
        for entry in entries {
            let matches = entry.names.compactMap { byName[$0] }
            guard let best = matches.max(by: { $0.songCount < $1.songCount }) else { continue }
            cards.append(TopGenre(title: entry.title, genre: best))
        }
        if !cards.isEmpty {
            return cards.sorted { first, second in
                if first.genre.songCount != second.genre.songCount {
                    return first.genre.songCount > second.genre.songCount
                }
                return first.title.localizedStandardCompare(second.title) == .orderedAscending
            }
        }
        return genres
            .sorted { first, second in
                if first.songCount != second.songCount {
                    return first.songCount > second.songCount
                }
                return first.name.localizedStandardCompare(second.name) == .orderedAscending
            }
            .prefix(12)
            .map { TopGenre(title: title(for: $0.name), genre: $0) }
    }

    /// The display title of a server genre name, following the server's own rule.
    ///
    /// Splits at spaces and hyphens and keeps the separators. A word with a
    /// vowel gets a capital first letter, a word without one becomes uppercase.
    ///
    /// - Parameter name: The genre name as the server stores it.
    /// - Returns: The title to show.
    package static func title(for name: String) -> String {
        var output = ""
        var word = ""
        for character in name {
            if character == " " || character == "-" {
                output += fold(word)
                word = ""
                output.append(character)
            } else {
                word.append(character)
            }
        }
        output += fold(word)
        return output
    }

    /// Folds one word of a genre name: capitalizes it when it has a vowel and
    /// uppercases it otherwise.
    ///
    /// - Parameter word: The word to fold.
    /// - Returns: The folded word.
    private static func fold(_ word: String) -> String {
        guard !word.isEmpty else { return "" }
        let hasVowel = word.contains { character in
            let lower = character.lowercased()
            return lower == "a" || lower == "e" || lower == "i" || lower == "o" || lower == "u" || lower == "y"
        }
        if hasVowel {
            return word.prefix(1).uppercased() + word.dropFirst()
        }
        return word.uppercased()
    }
}

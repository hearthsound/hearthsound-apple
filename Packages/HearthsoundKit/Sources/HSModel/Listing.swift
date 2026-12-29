// SPDX-License-Identifier: MPL-2.0
// Listing: sectioned song lists and album card labels.
import Foundation

/// One song row of a song list, with its position and a unique row id.
public struct SongEntry: Hashable, Sendable, Identifiable {
    /// The row's id: the song id, or `<songID>#<n>` for its n-th repeat.
    public let id: String
    /// The song's zero-based position in the whole list.
    public let index: Int
    /// The song shown.
    public let song: Song

    /// Creates a song entry.
    ///
    /// - Parameters:
    ///   - id: The unique row id.
    ///   - index: The zero-based position in the whole list.
    ///   - song: The song shown.
    public init(id: String, index: Int, song: Song) {
        self.id = id
        self.index = index
        self.song = song
    }
}

/// One section of a song list.
public struct SongSection: Hashable, Sendable, Identifiable {
    /// The section's id: a letter, `#`, `#end`, or empty for an unsectioned list.
    public let id: String
    /// The rows of the section, in list order.
    public let entries: [SongEntry]

    /// Creates a song section.
    ///
    /// - Parameters:
    ///   - id: The section id.
    ///   - entries: The rows, in list order.
    public init(id: String, entries: [SongEntry]) {
        self.id = id
        self.entries = entries
    }

    /// The title drawn above the section, or nil for an unsectioned list.
    ///
    /// The trailing section of songs without a leading letter is titled `#`.
    public var title: String? {
        if id.isEmpty { return nil }
        if id == "#end" { return "#" }
        return id
    }

    /// The section index letter, or nil when the list is unsectioned or the
    /// section is the trailing one.
    public var indexTitle: String? {
        if id.isEmpty || id == "#end" { return nil }
        return id
    }
}

/// A song list, in the original order and optionally split into letter sections.
///
/// A title-sorted list splits cleanly by the first letter. A list in another
/// order keeps its order: a song whose letter goes back stays in the current
/// section, `#` songs at the start form a leading `#` section, and songs after
/// the last letter that was not lower than every letter before it form one
/// trailing `#end` section, so a list that is not sorted never jumps backwards.
public struct SongList: Hashable, Sendable {
    /// The songs, in list order.
    public let songs: [Song]
    /// The sections, in list order.
    public let sections: [SongSection]

    /// Creates a song list.
    ///
    /// - Parameters:
    ///   - songs: The songs, in list order.
    ///   - indexed: Whether to split the songs into letter sections.
    public init(songs: [Song], indexed: Bool) {
        self.songs = songs
        let ids = Self.uniqueIDs(for: songs)
        guard indexed, !songs.isEmpty else {
            let entries = songs.indices.map { index in
                SongEntry(id: ids[index], index: index, song: songs[index])
            }
            self.sections = entries.isEmpty ? [] : [SongSection(id: "", entries: entries)]
            return
        }
        self.sections = Self.sectioned(songs, ids: ids)
    }

    /// The title's index letter: the folded first character when it is A-Z,
    /// otherwise `#`.
    static func letter(for title: String) -> String {
        let folded = title.folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        let trimmed = folded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "#" }
        let upper = String(first).uppercased()
        guard upper.count == 1, let scalar = upper.unicodeScalars.first,
              (65...90).contains(scalar.value)
        else { return "#" }
        return upper
    }

    /// The rank used to order index letters: `#` sorts before A.
    private static func rank(_ letter: String) -> Int {
        guard letter.count == 1, let scalar = letter.unicodeScalars.first,
              (65...90).contains(scalar.value)
        else { return -1 }
        return Int(scalar.value) - 65
    }

    /// Splits songs into letter sections.
    private static func sectioned(_ songs: [Song], ids: [String]) -> [SongSection] {
        let letters = songs.map { letter(for: $0.title) }
        let ranks = letters.map(rank)
        // The last position that is a letter no earlier letter exceeded.
        var highest = Int.min
        var lastAnchored = -1
        for (index, value) in ranks.enumerated() {
            if value >= highest && value >= 0 {
                lastAnchored = index
            }
            highest = max(highest, value)
        }
        guard lastAnchored >= 0 else {
            let entries = songs.indices.map { index in
                SongEntry(id: ids[index], index: index, song: songs[index])
            }
            return [SongSection(id: "#", entries: entries)]
        }
        var sections: [SongSection] = []
        var currentID: String?
        var current: [SongEntry] = []
        var currentRank = Int.min
        for index in 0...lastAnchored {
            let letter = letters[index]
            let rank = ranks[index]
            let entry = SongEntry(id: ids[index], index: index, song: songs[index])
            if let id = currentID {
                if letter == "#" || rank < currentRank {
                    current.append(entry)
                } else if rank > currentRank {
                    sections.append(SongSection(id: id, entries: current))
                    currentID = letter
                    current = [entry]
                    currentRank = rank
                } else {
                    current.append(entry)
                }
            } else if letter == "#" {
                currentID = "#"
                current = [entry]
                currentRank = -1
            } else {
                currentID = letter
                current = [entry]
                currentRank = rank
            }
        }
        if let currentID {
            sections.append(SongSection(id: currentID, entries: current))
        }
        if lastAnchored + 1 < songs.count {
            let trailing = (lastAnchored + 1..<songs.count).map { index in
                SongEntry(id: ids[index], index: index, song: songs[index])
            }
            sections.append(SongSection(id: "#end", entries: trailing))
        }
        return sections
    }

    /// The row id of each song: the song id, or `<id>#<n>` for its n-th
    /// occurrence after the first.
    private static func uniqueIDs(for songs: [Song]) -> [String] {
        var counts: [String: Int] = [:]
        return songs.map { song in
            let count = (counts[song.id] ?? 0) + 1
            counts[song.id] = count
            return count == 1 ? song.id : "\(song.id)#\(count)"
        }
    }
}

/// What one grid of album cards calls each album and what it says under the name.
///
/// Albums that share a title and an artist are versions of one album: their
/// cards append the edition label when one is stated, and cards that would still
/// read the same state the year under the name instead.
public struct AlbumLabels: Hashable, Sendable {
    /// The title on each card, by album id.
    public let titles: [String: String]
    /// The line under each title, by album id.
    public let subtitles: [String: String]

    /// Builds the labels of one grid's cards.
    ///
    /// - Parameters:
    ///   - albums: The albums the grid draws, in its order.
    ///   - subtitle: Builds the line under the title before the year is added.
    public init(_ albums: [Album], subtitle: (Album) -> String = \.artistLine) {
        var titles: [String: String] = [:]
        var subtitles: [String: String] = [:]
        var groups: [String: [Album]] = [:]
        var groupOrder: [String] = []
        for album in albums {
            titles[album.id] = album.title
            subtitles[album.id] = subtitle(album)
            let key = album.title + "\u{0}" + album.artistLine
            if groups[key] == nil {
                groups[key] = []
                groupOrder.append(key)
            }
            groups[key, default: []].append(album)
        }
        for key in groupOrder {
            guard let group = groups[key], group.count >= 2 else { continue }
            for album in group {
                let edition = album.edition ?? ""
                if !edition.isEmpty {
                    titles[album.id] = "\(album.title) (\(edition))"
                }
            }
            var buckets: [String: [Album]] = [:]
            var bucketOrder: [String] = []
            for album in group {
                let bucketKey = (titles[album.id] ?? "") + "\u{0}" + (subtitles[album.id] ?? "")
                if buckets[bucketKey] == nil {
                    buckets[bucketKey] = []
                    bucketOrder.append(bucketKey)
                }
                buckets[bucketKey, default: []].append(album)
            }
            for bucketKey in bucketOrder {
                guard let bucket = buckets[bucketKey], bucket.count >= 2 else { continue }
                for album in bucket {
                    subtitles[album.id] = Self.withYear(subtitles[album.id], album: album)
                }
            }
        }
        self.titles = titles
        self.subtitles = subtitles
    }

    /// Adds an album's year to a subtitle, or states the year alone.
    private static func withYear(_ subtitle: String?, album: Album) -> String {
        let year: String
        if let value = album.year, value > 0 {
            year = String(value)
        } else {
            year = "No year"
        }
        guard let subtitle, !subtitle.isEmpty else { return year }
        if year != "No year", subtitle.contains(year) {
            return subtitle
        }
        return "\(subtitle) - \(year)"
    }
}

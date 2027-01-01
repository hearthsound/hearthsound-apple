// SPDX-License-Identifier: MPL-2.0
// Lyrics: a song's lyrics with optional line times and verse breaks.
import Foundation

/// One line of a song's lyrics.
public struct LyricsLine: Codable, Hashable, Sendable, Identifiable {
    /// The line's position in the lyrics, starting at 0.
    public let id: Int
    /// The line's text; empty in synced lyrics for a short gap.
    public let text: String
    /// When the line starts in seconds, or nil when the lyrics are not synced.
    public let start: TimeInterval?
    /// Whether the line opens a verse in plain lyrics.
    public let opensVerse: Bool

    /// Creates a lyrics line.
    ///
    /// - Parameters:
    ///   - id: The line's position in the lyrics.
    ///   - text: The line's text.
    ///   - start: When the line starts in seconds, or nil when the lyrics are not synced.
    ///   - opensVerse: Whether the line opens a verse.
    public init(id: Int, text: String, start: TimeInterval?, opensVerse: Bool) {
        self.id = id
        self.text = text
        self.start = start
        self.opensVerse = opensVerse
    }
}

/// A song's lyrics: synced lines with start times, or plain lines grouped into verses.
public struct Lyrics: Codable, Hashable, Sendable {
    /// Whether the lines carry times.
    public let isSynced: Bool
    /// The lines in reading order.
    public let lines: [LyricsLine]

    /// Creates lyrics.
    ///
    /// - Parameters:
    ///   - isSynced: Whether the lines carry times.
    ///   - lines: The lines in reading order.
    public init(isSynced: Bool, lines: [LyricsLine]) {
        self.isSynced = isSynced
        self.lines = lines
    }

    /// The line that plays at a position: the last line whose start is at or before the position.
    ///
    /// - Parameter position: The song position in seconds.
    /// - Returns: The index of the line, 0 before the first line and for plain lyrics.
    public func lineIndex(at position: TimeInterval) -> Int {
        var current = 0
        for (index, line) in lines.enumerated() {
            if let start = line.start, start <= position {
                current = index
            }
        }
        return current
    }

    /// The line that plays at a position while another line is shown.
    ///
    /// Reported positions arrive slightly late, so one just before the shown line's start keeps that line
    /// instead of flickering back to the one before it.
    ///
    /// - Parameters:
    ///   - position: The song position in seconds.
    ///   - shown: The index of the line shown now.
    /// - Returns: The index of the line to show.
    public func lineIndex(at position: TimeInterval, showing shown: Int) -> Int {
        let index = lineIndex(at: position)
        if index < shown, lines.indices.contains(shown), let start = lines[shown].start, start - position < 0.3 {
            return shown
        }
        return index
    }

    /// When the next line starts.
    ///
    /// - Parameter position: The song position in seconds.
    /// - Returns: The first line start after the position, or nil after the last one and for plain lyrics.
    public func nextStart(after position: TimeInterval) -> TimeInterval? {
        lines.lazy.compactMap(\.start).first { $0 > position }
    }
}

/// The answer stored for a downloaded song: its lyrics, or nil when the server had none.
public struct StoredLyrics: Codable, Hashable, Sendable {
    /// The song's lyrics, or nil when the server has none.
    public var lyrics: Lyrics?

    /// Creates a stored lyrics answer.
    ///
    /// - Parameter lyrics: The song's lyrics, or nil when the server has none.
    public init(lyrics: Lyrics?) {
        self.lyrics = lyrics
    }
}

// SPDX-License-Identifier: MPL-2.0
// Lyrics: a song's lyrics with optional line times and verse breaks.
import Foundation

/// One line of a song's lyrics.
public struct LyricsLine: Hashable, Sendable, Identifiable {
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
public struct Lyrics: Hashable, Sendable {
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
}

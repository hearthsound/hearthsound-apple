// SPDX-License-Identifier: MPL-2.0
// LyricsTests: the line that plays at a position.
import Foundation
import HSModel
import Testing

/// The tests of `Lyrics.lineIndex(at:)`.
@Suite("Lyrics")
struct LyricsTests {
    /// A synced song: before the first line, on a line, between lines and past the last.
    @Test func lineIndexOnSyncedLyrics() {
        let lyrics = Lyrics(isSynced: true, lines: [
            LyricsLine(id: 0, text: "One", start: 0.5, opensVerse: false),
            LyricsLine(id: 1, text: "Two", start: 3.5, opensVerse: false),
            LyricsLine(id: 2, text: "Three", start: 6.5, opensVerse: false),
        ])
        #expect(lyrics.lineIndex(at: 0) == 0)
        #expect(lyrics.lineIndex(at: 0.49) == 0)
        #expect(lyrics.lineIndex(at: 0.5) == 0)
        #expect(lyrics.lineIndex(at: 3.4) == 0)
        #expect(lyrics.lineIndex(at: 3.5) == 1)
        #expect(lyrics.lineIndex(at: 6.6) == 2)
        #expect(lyrics.lineIndex(at: 99) == 2)
    }

    /// Before the first line, and on plain lyrics, the first line is current.
    @Test func lineIndexBeforeStartAndPlain() {
        let synced = Lyrics(isSynced: true, lines: [
            LyricsLine(id: 0, text: "One", start: 2, opensVerse: false),
            LyricsLine(id: 1, text: "Two", start: 4, opensVerse: false),
        ])
        #expect(synced.lineIndex(at: 0) == 0)
        #expect(synced.lineIndex(at: 1.99) == 0)
        #expect(synced.lineIndex(at: 2) == 0)

        let plain = Lyrics(isSynced: false, lines: [
            LyricsLine(id: 0, text: "One", start: nil, opensVerse: false),
            LyricsLine(id: 1, text: "Two", start: nil, opensVerse: false),
        ])
        #expect(plain.lineIndex(at: 10) == 0)
    }
}

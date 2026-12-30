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
        #expect(plain.nextStart(after: 0) == nil)
    }

    /// A position reported slightly late keeps the shown line; a real step back leaves it.
    @Test func lateReportKeepsTheShownLine() {
        let lyrics = Lyrics(isSynced: true, lines: [
            LyricsLine(id: 0, text: "One", start: 0, opensVerse: false),
            LyricsLine(id: 1, text: "Two", start: 3, opensVerse: false),
            LyricsLine(id: 2, text: "Three", start: 6, opensVerse: false),
        ])
        #expect(lyrics.lineIndex(at: 5.9, showing: 2) == 2)
        #expect(lyrics.lineIndex(at: 5.5, showing: 2) == 1)
        #expect(lyrics.lineIndex(at: 1, showing: 2) == 0)
        #expect(lyrics.lineIndex(at: 6, showing: 0) == 2)
        // A shown line that shorter lyrics no longer have.
        #expect(lyrics.lineIndex(at: 3, showing: 9) == 1)
    }

    /// The next start is the first one strictly after the position, and none after the last line.
    @Test func nextStartIsStrictlyLater() {
        let lyrics = Lyrics(isSynced: true, lines: [
            LyricsLine(id: 0, text: "One", start: 2, opensVerse: false),
            LyricsLine(id: 1, text: "Two", start: 4, opensVerse: false),
        ])
        #expect(lyrics.nextStart(after: 0) == 2)
        #expect(lyrics.nextStart(after: 2) == 4)
        #expect(lyrics.nextStart(after: 4) == nil)
    }
}

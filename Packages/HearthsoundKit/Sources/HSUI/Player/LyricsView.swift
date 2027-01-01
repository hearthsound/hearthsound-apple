// SPDX-License-Identifier: MPL-2.0
// LyricsView: the player's lyrics panel that follows the song and seeks on a tap.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// The lyrics panel of the player: synced lines that follow the song, or plain lines by verse.
struct LyricsView: View {
    /// The signed-in session.
    let session: SessionModel

    /// The panel for the lyrics model's state.
    @ViewBuilder
    var body: some View {
        let model = session.lyrics
        switch model.state {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(Text("Loading", bundle: #bundle))
        case .none:
            ContentUnavailableView {
                Label {
                    Text("No Lyrics", bundle: #bundle)
                } icon: {
                    Image(systemName: "quote.bubble")
                }
            }
        case .failed(let error):
            ContentUnavailableView {
                Label {
                    Text("Could Not Load Lyrics", bundle: #bundle)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                Text(verbatim: StatusMessage(error: error).text)
            } actions: {
                Button {
                    model.retry()
                } label: {
                    Text("Try Again", bundle: #bundle)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("lyrics.retry")
            }
        case .lyrics(let value):
            if value.isSynced {
                SyncedLyricsView(playback: session.playback, lyrics: value)
                    .padding(.horizontal, PlayerLayout.margin)
            } else {
                plain(value)
            }
        }
    }

    /// The plain lyrics: verses with space between them and a note that they are not synced.
    ///
    /// - Parameter lyrics: The plain lyrics.
    /// - Returns: The verses.
    private func plain(_ lyrics: Lyrics) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("Not synced to the music", bundle: #bundle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                ForEach(verses(of: lyrics), id: \.first?.id) { verse in
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(verse) { line in
                            Text(verbatim: line.text)
                                .font(.title2.weight(.bold))
                        }
                    }
                }
            }
            .padding(.horizontal, PlayerLayout.margin)
            .padding(.vertical, PlayerLayout.fade)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fadesAtEdges([.top, .bottom])
    }

    /// Splits plain lyrics into verses: a line that opens a verse starts a new one.
    ///
    /// - Parameter lyrics: The plain lyrics.
    /// - Returns: One array of lines per verse.
    private func verses(of lyrics: Lyrics) -> [[LyricsLine]] {
        var verses: [[LyricsLine]] = []
        for line in lyrics.lines {
            if line.opensVerse || verses.isEmpty {
                verses.append([])
            }
            verses[verses.count - 1].append(line)
        }
        return verses
    }
}

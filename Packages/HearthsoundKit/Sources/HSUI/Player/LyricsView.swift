// SPDX-License-Identifier: MPL-2.0
// LyricsView: the player's lyrics panel that follows the song and seeks on a tap.
import Foundation
import HSDesign
import HSModel
import HSPlayback
import HSScreens
import SwiftUI

/// The lyrics panel of the player: synced lines that follow the song, or plain lines by verse.
struct LyricsView: View {
    /// The signed-in session.
    let session: SessionModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var following = true
    @State private var skipFollowScroll = false
    @State private var holdTask: Task<Void, Never>?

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
                synced(value)
            } else {
                plain(value)
            }
        }
    }

    /// Whether the song is playing, so the line follows the clock.
    private var isPlaying: Bool {
        session.playback.phase == .playing && session.playback.isPlayRequested
    }

    /// The song position at an instant: the last reported position plus the time since it was reported.
    ///
    /// - Parameter now: The current time.
    /// - Returns: The position in seconds.
    private func position(at now: Date) -> TimeInterval {
        let playback = session.playback
        guard isPlaying else { return playback.position }
        return playback.position + max(0, now.timeIntervalSince(playback.positionDate))
    }

    /// The synced lyrics: bold lines, the current one in full strength, scrolled to follow the song.
    ///
    /// - Parameter lyrics: The synced lyrics.
    /// - Returns: The scrolling lines.
    private func synced(_ lyrics: Lyrics) -> some View {
        ScrollViewReader { proxy in
            TimelineView(.animation(minimumInterval: 0.1, paused: !isPlaying)) { context in
                let index = lyrics.lineIndex(at: position(at: context.date))
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(lyrics.lines) { line in
                            lineView(line, isCurrent: line.id == index, proxy: proxy)
                        }
                    }
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onScrollPhaseChange { _, phase, _ in
                    switch phase {
                    case .tracking, .interacting, .decelerating:
                        stopFollowing()
                    case .idle:
                        startHold()
                    case .animating:
                        break
                    @unknown default:
                        break
                    }
                }
                .onChange(of: index) { _, newIndex in
                    if following {
                        scroll(to: newIndex, proxy: proxy)
                    }
                }
                .onChange(of: following) { _, isFollowing in
                    if isFollowing, !skipFollowScroll {
                        scroll(to: index, proxy: proxy)
                    }
                    skipFollowScroll = false
                }
                .onAppear {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
        }
        .onDisappear {
            holdTask?.cancel()
            holdTask = nil
        }
    }

    /// Whether the listener may seek to a line: not while the song resolves, waits or failed.
    private var canSeek: Bool {
        switch session.playback.phase {
        case .resolving, .waiting, .failed:
            return false
        default:
            return true
        }
    }

    /// One synced line: a tap seeks to it; an empty line is a short gap.
    ///
    /// - Parameters:
    ///   - line: The line.
    ///   - isCurrent: Whether the line plays now.
    ///   - proxy: The scroll proxy, to show the tapped line at once.
    /// - Returns: The line view.
    @ViewBuilder
    private func lineView(_ line: LyricsLine, isCurrent: Bool, proxy: ScrollViewProxy) -> some View {
        if line.text.isEmpty {
            Text(verbatim: " ")
                .font(.title2.weight(.bold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(line.id)
                .accessibilityHidden(true)
        } else {
            Button {
                session.playback.seek(to: line.start ?? 0)
                if !following {
                    skipFollowScroll = true
                }
                resumeFollowing()
                scroll(to: line.id, proxy: proxy)
            } label: {
                Text(verbatim: line.text)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(isCurrent ? Color.primary : Color.secondary.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .padding(.vertical, 2)
            }
            .buttonStyle(.plain)
            .disabled(!canSeek)
            .id(line.id)
            .accessibilityIdentifier("lyrics.line.\(line.id)")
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
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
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

    /// Stops following the song while the listener scrolls by hand.
    private func stopFollowing() {
        holdTask?.cancel()
        holdTask = nil
        following = false
    }

    /// Starts following again four seconds after the listener stopped scrolling.
    private func startHold() {
        guard !following else { return }
        holdTask?.cancel()
        holdTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            following = true
        }
    }

    /// Follows the song again at once, after a tap.
    private func resumeFollowing() {
        holdTask?.cancel()
        holdTask = nil
        following = true
    }

    /// Scrolls the lines to keep one centred, without animation when Reduce Motion is on.
    ///
    /// - Parameters:
    ///   - index: The line to show.
    ///   - proxy: The scroll proxy.
    private func scroll(to index: Int, proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(index, anchor: .center)
        } else {
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(index, anchor: .center)
            }
        }
    }
}

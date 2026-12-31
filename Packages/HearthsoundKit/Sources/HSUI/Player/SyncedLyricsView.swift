// SPDX-License-Identifier: MPL-2.0
// SyncedLyricsView: lyrics that glide with the song, the playing line held in the centre.
import Foundation
import HSModel
import HSPlayback
import SwiftUI

/// Synced lyrics: the playing line stays in the centre at full size and strength, the lines around it are
/// smaller and fade with their distance. The lines glide by one as the song moves on.
///
/// Scrolling by hand stops the following until four seconds after the last scroll. Tapping a line seeks to it.
struct SyncedLyricsView: View {
    /// The playback the lines follow.
    let playback: PlaybackController
    /// The synced lyrics.
    let lyrics: Lyrics

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The index of the line in the centre.
    @State private var current = 0
    /// Whether the listener scrolled away from the playing line.
    @State private var isBrowsing = false
    @State private var returnTask: Task<Void, Never>?
    /// The tapped line, until playback reports it or the time runs out.
    @State private var awaitedSeek: AwaitedSeek?
    @State private var seekTask: Task<Void, Never>?
    /// The number of glides so far.
    @State private var glides = 0

    /// A tapped line whose seek playback has not confirmed yet.
    private struct AwaitedSeek {
        /// The index of the line.
        let line: Int
        /// When the line starts, in seconds.
        let start: TimeInterval
        /// When to stop waiting for it.
        let until: Date

        /// Whether the line stays in the centre although playback reports another position.
        ///
        /// - Parameter position: The reported song position in seconds.
        /// - Returns: True until the time runs out, and after that while the song is about to reach the line:
        ///   a transcode starts at the full second before it.
        func holds(at position: TimeInterval) -> Bool {
            Date() < until || (start - 1 ..< start).contains(position)
        }
    }

    /// The scrolling lines with room above the first and below the last, so each of them can reach the centre.
    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    // Not lazy: scrolling to a line needs the real height of every line before it.
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(lyrics.lines) { line in
                            SyncedLyricsLine(
                                line: line,
                                distance: min(abs(line.id - current), SyncedLyricsLine.farthest),
                                canSeek: canSeek,
                                reduceMotion: reduceMotion
                            ) {
                                select(line, proxy: proxy)
                            }
                            .equatable()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, geometry.size.height / 2)
                }
                .scrollIndicators(.hidden)
                .mask(edgeFade)
                .background {
                    LyricsClock(playback: playback, lyrics: lyrics) { position in
                        follow(position, proxy: proxy)
                    }
                    #if os(iOS)
                    GlideFrameRate(glides: glides)
                    #endif
                }
                .onScrollPhaseChange { oldPhase, newPhase in
                    scrollPhaseChanged(from: oldPhase, to: newPhase, proxy: proxy)
                }
                .onAppear {
                    current = lyrics.lineIndex(at: LyricsClock.position(of: playback))
                    centre(proxy, animated: false)
                }
                .onChange(of: geometry.size) {
                    centre(proxy, animated: false)
                }
                .onChange(of: dynamicTypeSize) {
                    centre(proxy, animated: false)
                }
                .onChange(of: lyrics) {
                    // The old index means another line in the new lyrics.
                    awaitedSeek = nil
                    seekTask?.cancel()
                    current = lyrics.lineIndex(at: LyricsClock.position(of: playback))
                    centre(proxy, animated: false)
                }
            }
        }
        .onDisappear {
            returnTask?.cancel()
            seekTask?.cancel()
        }
    }

    /// The mask that lets lines fade in at the bottom and out at the top.
    private var edgeFade: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.12),
                .init(color: .black, location: 0.88),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// Whether the listener may seek to a line: not while nothing is loaded, or the song resolves, waits or failed.
    private var canSeek: Bool {
        switch playback.phase {
        case .idle, .resolving, .waiting, .findingSongs, .failed:
            return false
        default:
            return true
        }
    }

    /// Applies changes in the one movement that slides the lines and changes their size and strength together.
    ///
    /// With Reduce Motion the changes apply at once.
    ///
    /// - Parameter changes: What the glide moves.
    private func glide(_ changes: () -> Void) {
        guard !reduceMotion else {
            changes()
            return
        }
        glides += 1
        withAnimation(.smooth(duration: 0.55), changes)
    }

    /// Makes the line at a position the current one and, unless the listener is browsing, centres it.
    ///
    /// - Parameters:
    ///   - position: The song position in seconds.
    ///   - proxy: The scroll proxy.
    private func follow(_ position: TimeInterval, proxy: ScrollViewProxy) {
        let index = lyrics.lineIndex(at: position, showing: current)
        if let awaited = awaitedSeek {
            // Positions from before the seek still arrive for a moment.
            guard index == awaited.line || !awaited.holds(at: position) else { return }
            awaitedSeek = nil
        }
        guard index != current else { return }
        glide {
            current = index
            if !isBrowsing {
                proxy.scrollTo(index, anchor: .center)
            }
        }
    }

    /// Seeks to a tapped line and centres it at once. A line that has not arrived yet cannot be played, so its tap does nothing.
    ///
    /// When playback does not get there, the lines return to the one being heard.
    ///
    /// - Parameters:
    ///   - line: The tapped line.
    ///   - proxy: The scroll proxy.
    private func select(_ line: LyricsLine, proxy: ScrollViewProxy) {
        guard let start = line.start else { return }
        if playback.isGrowingStream, start > (playback.received ?? 0) { return }
        returnTask?.cancel()
        isBrowsing = false
        // Lines that start together count as the last of them, as they do while the song plays.
        let index = lyrics.lineIndex(at: start)
        awaitedSeek = AwaitedSeek(line: index, start: start, until: Date().addingTimeInterval(1.5))
        seekTask?.cancel()
        seekTask = Task {
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled else { return }
            follow(LyricsClock.position(of: playback), proxy: proxy)
        }
        playback.seek(to: start)
        glide {
            current = index
            proxy.scrollTo(index, anchor: .center)
        }
    }

    /// Lets the listener browse, and returns to the playing line four seconds after the last scroll.
    ///
    /// - Parameters:
    ///   - oldPhase: The phase that ended.
    ///   - newPhase: The phase that began.
    ///   - proxy: The scroll proxy.
    private func scrollPhaseChanged(from oldPhase: ScrollPhase, to newPhase: ScrollPhase, proxy: ScrollViewProxy) {
        switch newPhase {
        case .tracking:
            returnTask?.cancel()
        case .interacting:
            returnTask?.cancel()
            isBrowsing = true
        case .idle where isBrowsing:
            returnTask?.cancel()
            returnTask = Task {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                isBrowsing = false
                centre(proxy, animated: true)
            }
        case .idle where oldPhase == .tracking:
            // A touch that did not scroll may have stopped the lines between two places.
            centre(proxy, animated: true)
        default:
            break
        }
    }

    /// Scrolls the current line to the centre, unless the listener is browsing.
    ///
    /// - Parameters:
    ///   - proxy: The scroll proxy.
    ///   - animated: Whether the lines glide there.
    private func centre(_ proxy: ScrollViewProxy, animated: Bool) {
        guard !isBrowsing else { return }
        if animated {
            glide { proxy.scrollTo(current, anchor: .center) }
        } else {
            proxy.scrollTo(current, anchor: .center)
        }
    }
}

/// One synced line. It keeps its layout at every size, so growing never wraps the text differently.
private struct SyncedLyricsLine: View, Equatable {
    /// The distance from which on lines look the same.
    static let farthest = 3

    /// The line.
    let line: LyricsLine
    /// How many lines away the current one is, at most `farthest`.
    let distance: Int
    /// Whether a tap may seek.
    let canSeek: Bool
    /// Whether glides are off; the action depends on it.
    let reduceMotion: Bool
    /// Seeks to the line.
    let action: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast

    /// Compares what the line draws, so only lines whose look changes are drawn again.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line == rhs.line && lhs.distance == rhs.distance && lhs.canSeek == rhs.canSeek
            && lhs.reduceMotion == rhs.reduceMotion
    }

    /// The line as a button, or a gap for an empty line.
    var body: some View {
        if line.text.isEmpty {
            Text(verbatim: " ")
                .font(.title2.weight(.bold))
                .accessibilityHidden(true)
        } else {
            Button(action: action) {
                Text(verbatim: line.text)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSeek)
            .opacity(opacity)
            .scaleEffect(distance == 0 ? 1 : 0.92, anchor: .leading)
            .accessibilityAddTraits(distance == 0 ? .isSelected : [])
            .accessibilityIdentifier("lyrics.line.\(line.id)")
        }
    }

    /// Full strength for the current line, less with the distance; stronger with Increase Contrast.
    private var opacity: Double {
        if distance == 0 {
            return 1
        }
        if contrast == .increased {
            return 0.7
        }
        return [0.5, 0.4, 0.3][min(distance, Self.farthest) - 1]
    }
}

/// An invisible view that reports the song position whenever playback does, and exactly when a line starts.
///
/// It is a view of its own so that position events do not evaluate the lines.
private struct LyricsClock: View {
    /// The playback to follow.
    let playback: PlaybackController
    /// The lyrics whose line starts are reported.
    let lyrics: Lyrics
    /// Receives the song position in seconds.
    let onPosition: (TimeInterval) -> Void

    /// What restarts the clock.
    private struct Tick: Equatable {
        let position: TimeInterval
        let date: Date
        let isPlaying: Bool
        let lyrics: Lyrics
    }

    /// Nothing visible; the task runs the clock.
    var body: some View {
        Color.clear
            .task(id: Tick(
                position: playback.position,
                date: playback.positionDate,
                isPlaying: Self.isPlaying(playback),
                lyrics: lyrics
            )) {
                await run()
            }
    }

    /// Reports the position now and at each line start until playback reports a new position.
    private func run() async {
        var position = Self.position(of: playback)
        while !Task.isCancelled {
            onPosition(position)
            guard Self.isPlaying(playback), let next = lyrics.nextStart(after: position) else { return }
            try? await Task.sleep(for: .seconds(next - position))
            position = max(next, Self.position(of: playback))
        }
    }

    /// Whether the song position moves with the time.
    ///
    /// - Parameter playback: The playback.
    /// - Returns: True while the song is heard.
    private static func isPlaying(_ playback: PlaybackController) -> Bool {
        playback.phase == .playing && playback.isPlayRequested
    }

    /// The song position now: the last reported one plus the time since then.
    ///
    /// - Parameter playback: The playback.
    /// - Returns: The position in seconds.
    static func position(of playback: PlaybackController) -> TimeInterval {
        guard isPlaying(playback) else { return playback.position }
        return playback.position + max(0, Date().timeIntervalSince(playback.positionDate))
    }
}

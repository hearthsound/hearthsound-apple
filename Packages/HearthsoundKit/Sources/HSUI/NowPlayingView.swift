// SPDX-License-Identifier: MPL-2.0
// NowPlayingView: the full Now Playing sheet with scrubber, controls and failure details.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import SwiftUI

/// The Now Playing sheet for the current queue song.
struct NowPlayingView: View {
    /// The signed-in session.
    let session: SessionModel

    @Environment(\.dismiss) private var dismiss
    @State private var scrubPosition: TimeInterval?
    @State private var showDetails = false

    /// The sheet content.
    var body: some View {
        NavigationStack {
            Group {
                if let song = session.playback.currentQueueSong {
                    playerContent(song)
                } else {
                    ContentUnavailableView {
                        Label {
                            Text("Not Playing", bundle: #bundle)
                        } icon: {
                            Image(systemName: "music.note")
                        }
                    }
                }
            }
            .navigationTitle(Text("Now Playing", bundle: #bundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Done", bundle: #bundle)
                    }
                }
            }
        }
    }

    /// The scrollable player for one song.
    private func playerContent(_ song: Song) -> some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 20) {
                    ArtworkView(
                        id: song.hasImage ? song.artworkID : nil,
                        symbol: "music.note",
                        loader: session.artwork,
                        pixelSize: 600,
                        side: 280
                    )
                    VStack(spacing: 4) {
                        Text(song.title)
                            .font(.title2)
                            .fontWeight(.semibold)
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("player.title")
                        Text(song.artistLine)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        if let status = session.playback.statusText {
                            Text(status)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .accessibilityIdentifier("player.status")
                        }
                    }
                    Spacer(minLength: 24)
                    scrubber
                    controls
                    if let details = session.playback.failureDetailText {
                        Button {
                            showDetails = true
                        } label: {
                            Text("Details", bundle: #bundle)
                        }
                        .alert(Text("Could Not Play", bundle: #bundle), isPresented: $showDetails) {
                            Button {
                            } label: {
                                Text("OK", bundle: #bundle)
                            }
                        } message: {
                            Text(verbatim: details)
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 16)
                .padding(.bottom, 24)
                .frame(minHeight: proxy.size.height, alignment: .top)
            }
        }
    }

    /// The position slider limited to the received extent, and the time labels.
    private var scrubber: some View {
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: {
                        min(scrubPosition ?? session.playback.position, sliderUpperBound)
                    },
                    set: { newValue in
                        if scrubPosition != nil || newValue != session.playback.position {
                            scrubPosition = newValue
                        }
                    }
                ),
                in: 0...sliderUpperBound,
                onEditingChanged: { editing in
                    if editing {
                        scrubPosition = min(session.playback.position, sliderUpperBound)
                    } else if let target = scrubPosition {
                        scrubPosition = nil
                        session.playback.seek(to: target)
                    }
                }
            )
            .accessibilityLabel(Text("Playback position", bundle: #bundle))
            HStack {
                Text(TimeText.string(scrubPosition ?? session.playback.position))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("player.elapsed")
                Spacer()
                Text(TimeText.string(session.playback.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The previous, play/pause or Try Again, and next controls.
    private var controls: some View {
        HStack(spacing: 32) {
            Button {
                session.playback.previous()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.title2)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Previous", bundle: #bundle))

            centerControl

            Button {
                session.playback.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title2)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Next", bundle: #bundle))
            .accessibilityIdentifier("player.next")
        }
    }

    /// The center control: Try Again when failed, otherwise play or pause.
    @ViewBuilder
    private var centerControl: some View {
        if case .failed = session.playback.phase {
            Button {
                session.playback.retry()
            } label: {
                Text("Try Again", bundle: #bundle)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("player.playPause")
        } else if case .idle = session.playback.phase {
            Button {
                session.playback.play()
            } label: {
                Image(systemName: "play.fill")
                    .font(.title)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Play", bundle: #bundle))
            .accessibilityIdentifier("player.playPause")
        } else {
            Button {
                session.playback.togglePlayPause()
            } label: {
                Image(systemName: session.playback.isPlayRequested ? "pause.fill" : "play.fill")
                    .font(.title)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(playPauseLabel))
            .accessibilityIdentifier("player.playPause")
        }
    }

    /// The largest value the scrubber may reach.
    private var sliderUpperBound: TimeInterval {
        let playback = session.playback
        let base = playback.received ?? playback.duration ?? max(playback.position, 0.1)
        if let duration = playback.duration, duration > 0 {
            return max(min(base, duration), 0.1)
        }
        return max(base, 0.1)
    }

    /// The play or pause accessibility label for the current request state.
    private var playPauseLabel: String {
        if session.playback.isPlayRequested {
            return String(localized: "Pause", bundle: #bundle)
        }
        return String(localized: "Play", bundle: #bundle)
    }
}

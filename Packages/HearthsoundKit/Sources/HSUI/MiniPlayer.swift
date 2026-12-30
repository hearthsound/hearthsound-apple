// SPDX-License-Identifier: MPL-2.0
// MiniPlayer: the bottom accessory showing the current song and playback controls.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The persistent mini player shown in the tab bar accessory while the queue
/// is not empty. Tapping the song opens the full player.
struct MiniPlayer: View {
    /// The signed-in session.
    let session: SessionModel
    /// The current queue song.
    let song: Song
    /// The namespace linking the artwork to the player that zooms out of it.
    let namespace: Namespace.ID

    @Environment(Router.self) private var router

    /// The mini player row with open, play/pause and next buttons.
    var body: some View {
        HStack(spacing: 12) {
            Button {
                router.showsPlayer = true
            } label: {
                HStack(spacing: 12) {
                    ArtworkView(
                        id: song.hasImage ? song.artworkID : nil,
                        symbol: "music.note",
                        loader: session.artwork,
                        pixelSize: 300,
                        side: 32
                    )
                    .matchedTransitionSource(id: "player", in: namespace)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title)
                            .font(.subheadline)
                            .lineLimit(1)
                        if let status = session.playback.statusText {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text(song.artistLine)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("mini.open")

            HStack(spacing: 0) {
                Button {
                    session.playback.togglePlayPause()
                } label: {
                    Image(systemName: session.playback.isPlayRequested ? "pause.fill" : "play.fill")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(playPauseLabel))
                .accessibilityIdentifier("mini.playPause")

                Button {
                    session.playback.next()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.body)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Next", bundle: #bundle))
            }
            // Caps the symbols so they stay inside the bar and clear of the song text at accessibility sizes.
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
    }

    /// The play or pause accessibility label for the current request state.
    private var playPauseLabel: String {
        if session.playback.isPlayRequested {
            return String(localized: "Pause", bundle: #bundle)
        }
        return String(localized: "Play", bundle: #bundle)
    }
}

// SPDX-License-Identifier: MPL-2.0
// PlayerControls: shuffle, previous, play or pause, next and repeat of the player.
import Foundation
import HSDesign
import HSModel
import HSPlayback
import HSScreens
import SwiftUI

/// The five playback controls of the player: Shuffle, Previous, Play or Pause
/// (Try Again after a failure), Next and Repeat.
struct PlayerControls: View {
    /// The signed-in session.
    let session: SessionModel

    /// The row of controls.
    var body: some View {
        HStack(spacing: 0) {
            shuffleButton
            Spacer(minLength: 4)
            previousButton
            Spacer(minLength: 4)
            centerButton
            Spacer(minLength: 4)
            nextButton
            Spacer(minLength: 4)
            repeatButton
        }
    }

    /// The shuffle toggle, filled with the accent while shuffle is on.
    private var shuffleButton: some View {
        let isShuffled = session.playback.isShuffled
        return Button {
            session.playback.setShuffle(!isShuffled)
        } label: {
            toggleLabel("shuffle", isActive: isShuffled)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Shuffle", bundle: #bundle))
        .accessibilityValue(Text(isShuffled ? "On" : "Off", bundle: #bundle))
        .accessibilityIdentifier("player.shuffle")
    }

    /// The repeat toggle, cycling off, all and one like the web client.
    private var repeatButton: some View {
        let mode = session.playback.repeatMode
        let symbol = mode == .one ? "repeat.1" : "repeat"
        return Button {
            let next: RepeatMode
            switch mode {
            case .off: next = .all
            case .all: next = .one
            case .one: next = .off
            }
            session.playback.setRepeatMode(next)
        } label: {
            toggleLabel(symbol, isActive: mode != .off)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Repeat", bundle: #bundle))
        .accessibilityValue(Text(repeatValue(mode), bundle: #bundle))
        .accessibilityIdentifier("player.repeat")
    }

    /// A toggle symbol with its accent fill while it is on.
    ///
    /// - Parameters:
    ///   - symbol: The SF Symbol name.
    ///   - isActive: Whether the toggle is on.
    /// - Returns: The button label.
    private func toggleLabel(_ symbol: String, isActive: Bool) -> some View {
        ZStack {
            if isActive {
                Circle()
                    .fill(Color.hsRunning)
                    .frame(width: 32, height: 32)
            }
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
        }
        .frame(width: 44, height: 44)
        .foregroundStyle(isActive ? Color.hsOnAccent : Color.primary)
        .contentShape(Rectangle())
    }

    /// The spoken repeat mode.
    ///
    /// - Parameter mode: The repeat mode.
    /// - Returns: Its label key.
    private func repeatValue(_ mode: RepeatMode) -> LocalizedStringKey {
        switch mode {
        case .off: return "Off"
        case .all: return "All"
        case .one: return "One"
        }
    }

    /// The previous-song button, restarting the song after three seconds.
    private var previousButton: some View {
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
        .accessibilityIdentifier("player.previous")
    }

    /// The next-song button.
    private var nextButton: some View {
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

    /// The middle control: Try Again after a failure, Play when idle, otherwise play or pause.
    @ViewBuilder
    private var centerButton: some View {
        switch session.playback.phase {
        case .failed:
            Button {
                session.playback.retry()
            } label: {
                Text("Try Again", bundle: #bundle)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("player.playPause")
        case .idle:
            Button {
                session.playback.play()
            } label: {
                Image(systemName: "play.fill")
                    .font(.largeTitle)
                    .frame(width: 52, height: 52)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Play", bundle: #bundle))
            .accessibilityIdentifier("player.playPause")
        default:
            let isRequested = session.playback.isPlayRequested
            Button {
                session.playback.togglePlayPause()
            } label: {
                Image(systemName: isRequested ? "pause.fill" : "play.fill")
                    .font(.largeTitle)
                    .frame(width: 52, height: 52)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(isRequested ? "Pause" : "Play", bundle: #bundle))
            .accessibilityIdentifier("player.playPause")
        }
    }
}

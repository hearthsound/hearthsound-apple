// SPDX-License-Identifier: MPL-2.0
// PlayerScrubber: the position slider with elapsed time, quality and remaining time.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import SwiftUI

/// The scrubber of the player: a slider over the song's duration that seeks on
/// release, the elapsed time, the quality label and the remaining time.
struct PlayerScrubber: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var scrubPosition: TimeInterval?
    @State private var scrubEntryID: Int?

    /// The slider and its time labels.
    var body: some View {
        let playback = session.playback
        let upper = sliderUpperBound(playback)
        let current = min(scrubPosition ?? playback.position, upper)
        VStack(spacing: 2) {
            Slider(
                value: Binding(
                    get: { max(0, min(current, upper)) },
                    set: { newValue in
                        if scrubPosition != nil || newValue != playback.position {
                            scrubPosition = newValue
                        }
                    }
                ),
                in: 0...upper,
                enabledBounds: 0...enabledBound(playback, upper: upper),
                label: {
                    Text("Playback position", bundle: #bundle)
                },
                onEditingChanged: { editing in
                    if editing {
                        scrubEntryID = playback.queue.currentEntry?.id
                        scrubPosition = min(playback.position, upper)
                    } else {
                        if let target = scrubPosition, scrubEntryID == playback.queue.currentEntry?.id {
                            playback.seek(to: target)
                        }
                        scrubPosition = nil
                        scrubEntryID = nil
                    }
                }
            )
            .sliderThumbVisibility(.hidden)
            .disabled(!isInteractive(playback))
            .accessibilityValue(Text(verbatim: valueText(current: current, playback: playback)))
            HStack(spacing: 8) {
                Text(TimeText.string(current))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("player.elapsed")
                Spacer(minLength: 4)
                if let label = playback.file.flatMap(QualityText.label) {
                    Text(verbatim: label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityIdentifier("player.quality")
                    Spacer(minLength: 4)
                }
                Text(verbatim: remainingText(playback, current: current))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: playback.queue.currentEntry?.id) { _, _ in
            scrubPosition = nil
            scrubEntryID = nil
        }
        .onChange(of: isInteractive(playback)) { _, interactive in
            if !interactive {
                scrubPosition = nil
            }
        }
    }

    /// The largest value the slider may take: the duration, or the position when it is not known yet.
    ///
    /// - Parameter playback: The playback state.
    /// - Returns: The upper bound of the slider.
    private func sliderUpperBound(_ playback: PlaybackController) -> TimeInterval {
        let receive: TimeInterval
        if let received = playback.received {
            receive = received
        } else {
            receive = playback.duration ?? 0
        }
        let base = max(playback.position, receive, playback.duration ?? 0)
        return max(base, 1)
    }

    /// The end of the range the listener may drag to: the received extent of a growing stream, otherwise the whole song.
    ///
    /// - Parameters:
    ///   - playback: The playback state.
    ///   - upper: The slider's upper bound.
    /// - Returns: The enabled upper bound.
    private func enabledBound(_ playback: PlaybackController, upper: TimeInterval) -> TimeInterval {
        guard playback.isGrowingStream else { return upper }
        return min(max(0, playback.received ?? 0), upper)
    }

    /// Whether the listener may drag the slider: not while resolving, waiting or after a failure.
    ///
    /// - Parameter playback: The playback state.
    /// - Returns: True when the slider is enabled.
    private func isInteractive(_ playback: PlaybackController) -> Bool {
        switch playback.phase {
        case .resolving, .waiting, .findingSongs, .failed:
            return false
        default:
            return true
        }
    }

    /// The remaining time as `-m:ss`, or a placeholder when the duration is not known.
    ///
    /// - Parameters:
    ///   - playback: The playback state.
    ///   - current: The shown position.
    /// - Returns: The remaining time text.
    private func remainingText(_ playback: PlaybackController, current: TimeInterval) -> String {
        guard let duration = playback.duration else { return TimeText.string(nil) }
        return "-" + TimeText.string(max(0, duration - current))
    }

    /// The VoiceOver value of the slider, such as "1:20 of 3:45".
    ///
    /// - Parameters:
    ///   - current: The shown position.
    ///   - playback: The playback state.
    /// - Returns: The spoken value.
    private func valueText(current: TimeInterval, playback: PlaybackController) -> String {
        String(
            format: String(localized: "%@ of %@", bundle: #bundle),
            TimeText.string(current),
            TimeText.string(playback.duration)
        )
    }
}

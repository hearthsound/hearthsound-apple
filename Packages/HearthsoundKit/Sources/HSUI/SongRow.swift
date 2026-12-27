// SPDX-License-Identifier: MPL-2.0
// SongRow: one search result row with artwork, title, artist and state symbol.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The display state of one song row.
enum SongRowState: Equatable {
    /// The file is stored on the server.
    case stored(Availability)
    /// The song exists only in the catalog.
    case remote
    /// The acquisition waits for a download source.
    case waiting(ParkReason?)
    /// An acquisition is running, with a percent when downloading.
    case acquiring(percent: Int?)
    /// The last acquisition failed.
    case failed

    /// Resolves the row state from the song and its latest acquisition.
    ///
    /// - Parameters:
    ///   - song: The song in the row.
    ///   - acquisition: The latest acquisition for the song, when one exists.
    /// - Returns: The state the row shows.
    static func resolve(song: Song, acquisition: Acquisition?) -> SongRowState {
        if let acquisition {
            if acquisition.state == .completed {
                return .stored(song.availability)
            }
            if acquisition.state == .failed || acquisition.state == .cancelled {
                return .failed
            }
            if acquisition.awaitingSource {
                return .waiting(acquisition.parkReason)
            }
            if acquisition.state == .downloading, let percent = acquisition.percent {
                return .acquiring(percent: percent)
            }
            return .acquiring(percent: nil)
        }
        if song.availability.isStored {
            return .stored(song.availability)
        }
        if song.availability == .remote {
            return .remote
        }
        if song.availability == .acquiring {
            return .acquiring(percent: nil)
        }
        if song.availability == .unavailable {
            return .failed
        }
        return .remote
    }

    /// The words VoiceOver reads for this state.
    var accessibilityText: String {
        switch self {
        case .stored(let availability):
            return availability.accessibilityText
        case .remote:
            return String(localized: "Not on server", bundle: #bundle)
        case .waiting(let parkReason):
            if parkReason == .sourceUnavailable {
                return String(localized: "Waiting for the download source to answer", bundle: #bundle)
            }
            return String(localized: "Waiting for a download source", bundle: #bundle)
        case .acquiring(let percent):
            if let percent {
                return String(
                    format: String(localized: "Downloading %lld%%", bundle: #bundle),
                    Int64(percent)
                )
            }
            return String(localized: "Searching sources", bundle: #bundle)
        case .failed:
            return String(localized: "Unavailable", bundle: #bundle)
        }
    }
}

/// One song row in the search results.
struct SongRow: View {
    /// The song shown.
    let song: Song
    /// The latest acquisition for the song, when one exists.
    let acquisition: Acquisition?
    /// Whether tapping the row may start playback.
    let playable: Bool
    /// The artwork loader.
    let loader: ArtworkLoader
    /// The action for tapping the row.
    let onPlay: () -> Void

    /// The row content as a single accessible button.
    var body: some View {
        let state = SongRowState.resolve(song: song, acquisition: acquisition)
        Button(action: onPlay) {
            HStack(spacing: 12) {
                ArtworkView(song: song, loader: loader, pixelSize: 96, pointSize: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .lineLimit(1)
                    Text(song.artistLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                stateView(state)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!playable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(song.title), \(song.artistLine)"))
        .accessibilityValue(Text(state.accessibilityText))
        .accessibilityIdentifier("search.row.\(song.id)")
    }

    /// The trailing symbol or progress ring for a row state.
    @ViewBuilder
    private func stateView(_ state: SongRowState) -> some View {
        switch state {
        case .stored:
            EmptyView()
        case .remote:
            Image(systemName: "icloud.and.arrow.down")
                .foregroundStyle(.secondary)
        case .waiting:
            Image(systemName: "hourglass")
                .foregroundStyle(.secondary)
        case .acquiring(let percent):
            if let percent {
                Gauge(value: Double(percent), in: 0...100) {
                    EmptyView()
                } currentValueLabel: {
                    Text(verbatim: "\(percent)")
                }
                .gaugeStyle(.accessoryCircular)
                .frame(width: 28, height: 28)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.red)
        }
    }
}

// SPDX-License-Identifier: MPL-2.0
// StationCard: station cards and rows that start or pause a station, with the state shown in place.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// A station card: mosaic cover with a radio badge, title and the line under it,
/// which becomes the failure message when one failed recently.
struct StationCard: View {
    /// The signed-in session.
    let session: SessionModel
    /// The station shown.
    let station: Station
    /// The card width, or nil to fill the proposed width.
    var width: CGFloat? = CardLayout.shelfWidth

    /// The card.
    var body: some View {
        let state = state
        Button {
            Task { await session.stations.toggle(station) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                MosaicView(covers: station.covers, loader: session.artwork, pixelSize: 600, side: width)
                    .overlay(alignment: .topLeading) {
                        CoverBadge(systemImage: "dot.radiowaves.left.and.right")
                    }
                    .overlay { StationStateOverlay(state: state) }
                CardText(hasSubtitle: true, alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(station.title)
                            .font(.subheadline)
                            .lineLimit(1)
                        if let failure = state.failure {
                            Text(verbatim: failure)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineLimit(1)
                        } else if !station.subtitle.isEmpty {
                            Text(station.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!session.isServerReachable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilityText))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("station.\(station.seed.key)")
    }

    /// The state the card shows.
    private var state: StationState {
        StationState(
            seed: station.seed,
            title: station.title,
            session: session
        )
    }

    /// The text VoiceOver reads: Start, Pause or Play with the title.
    private var accessibilityText: String {
        state.accessibilityText
    }
}

/// A station row for a list: the mosaic, title and subtitle, with its state on
/// the trailing edge; a tap starts the station or pauses and resumes it.
struct StationRow: View {
    /// The signed-in session.
    let session: SessionModel
    /// The station shown.
    let station: Station

    /// The row.
    var body: some View {
        let state = StationState(seed: station.seed, title: station.title, session: session)
        Button {
            Task { await session.stations.toggle(station) }
        } label: {
            HStack(spacing: 12) {
                MosaicView(covers: station.covers, loader: session.artwork, pixelSize: 300, side: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(station.title)
                        .lineLimit(1)
                    if let failure = state.failure {
                        Text(verbatim: failure)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    } else if !station.subtitle.isEmpty {
                        Text(station.subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if state.isStarting {
                    ProgressView()
                        .controlSize(.small)
                } else if state.isPlaying {
                    Image(systemName: "waveform")
                        .foregroundStyle(Color.hsRunning)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: state.accessibilityText))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("station.\(station.seed.key)")
    }
}

/// What a station card or row knows about its station right now.
struct StationState {
    /// Whether the start is in flight.
    let isStarting: Bool
    /// Whether the player follows this station.
    let isActive: Bool
    /// Whether the station plays right now.
    let isPlaying: Bool
    /// The failure message, when the last start failed recently.
    let failure: String?
    /// The station title, for VoiceOver.
    let title: String

    /// Reads the state of one seed from the session.
    ///
    /// - Parameters:
    ///   - seed: The station seed.
    ///   - title: The station title, for VoiceOver.
    ///   - session: The signed-in session.
    @MainActor
    init(seed: StationSeed, title: String, session: SessionModel) {
        self.title = title
        isStarting = session.stations.isStarting(seed)
        isActive = session.stations.isActive(seed)
        isPlaying = isActive && session.playback.isPlayRequested
        failure = session.stations.failures[seed.key].map(stationFailureText)
    }

    /// The spoken action with the station title: Start, Pause or Play.
    var accessibilityText: String {
        let verb: String
        if isStarting {
            verb = String(localized: "Starting", bundle: #bundle)
        } else if isActive {
            verb = isPlaying
                ? String(localized: "Pause", bundle: #bundle)
                : String(localized: "Play", bundle: #bundle)
        } else {
            verb = String(localized: "Start", bundle: #bundle)
        }
        if let failure {
            return "\(verb), \(title), \(failure)"
        }
        return "\(verb), \(title)"
    }
}

/// The spinner or waveform drawn over a station's cover or genre card: a spinner while the
/// start runs and a waveform while its songs play.
struct StationStateOverlay: View {
    /// The state to draw.
    let state: StationState
    /// Whether the mark is small, for a corner.
    var isCompact = false

    /// The mark, when one applies.
    var body: some View {
        if state.isStarting || state.isPlaying {
            Group {
                if state.isStarting {
                    ProgressView()
                        .controlSize(isCompact ? .small : .regular)
                        .tint(.white)
                } else {
                    Image(systemName: "waveform")
                        .font((isCompact ? Font.caption : .title3).weight(.semibold))
                        .foregroundStyle(.white)
                }
            }
            .padding(isCompact ? 0 : 10)
            .frame(width: isCompact ? 28 : nil, height: isCompact ? 28 : nil)
            .background(Circle().fill(.black.opacity(0.45)))
            // Covers do not grow with the text, so the mark on them does not either.
            .dynamicTypeSize(.large)
            .accessibilityHidden(true)
        }
    }
}

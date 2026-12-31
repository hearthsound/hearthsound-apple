// SPDX-License-Identifier: MPL-2.0
// StationCard: station cards, rows and genre rows that start or pause a station, with the state shown in place.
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
                    .overlay(alignment: .topLeading) { StationBadge() }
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
                    .overlay { StationStateOverlay(state: state) }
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

/// One genre row in the Radio tab: a tap starts a station of that genre or
/// pauses and resumes it, with the spinner, waveform or failure beside the name.
struct GenreStationRow: View {
    /// The signed-in session.
    let session: SessionModel
    /// The genre shown.
    let genre: Genre

    /// The row.
    var body: some View {
        let seed = StationSeed.foldedGenre(genre.name)
        let state = StationState(seed: seed, title: genre.name.localizedCapitalized, session: session)
        let station = Station(seed: seed, title: genre.name.localizedCapitalized)
        Button {
            Task { await session.stations.toggle(station) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: genre.name.localizedCapitalized)
                        .lineLimit(1)
                    if let failure = state.failure {
                        Text(verbatim: failure)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    } else {
                        Text("\(genre.songCount) songs", bundle: #bundle)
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
            .padding(.horizontal)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilityText))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("genre.\(seed.key)")
    }

    /// The text VoiceOver reads.
    private var accessibilityText: String {
        let verb: String
        if state.isStarting {
            verb = String(localized: "Starting", bundle: #bundle)
        } else if state.isActive {
            verb = state.isPlaying
                ? String(localized: "Pause", bundle: #bundle)
                : String(localized: "Play", bundle: #bundle)
        } else {
            verb = String(localized: "Start", bundle: #bundle)
        }
        return "\(verb), \(genre.name.localizedCapitalized)"
    }

    /// The state the row shows.
    private var state: StationState {
        StationState(seed: StationSeed.foldedGenre(genre.name), title: genre.name.localizedCapitalized, session: session)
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

/// The radio badge at the top left of a station cover.
struct StationBadge: View {
    /// The badge.
    var body: some View {
        Image(systemName: "dot.radiowaves.left.and.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.hsOnAccent)
            .frame(width: 28, height: 28)
            .background(Circle().fill(Color.hsRunning))
            .padding(8)
            .accessibilityHidden(true)
    }
}

/// The spinner or waveform drawn over a station cover: a spinner while the
/// start runs and a waveform while its songs play.
struct StationStateOverlay: View {
    /// The state to draw.
    let state: StationState

    /// The mark, when one applies.
    @ViewBuilder
    var body: some View {
        if state.isStarting {
            ProgressView()
                .tint(.white)
                .padding(10)
                .background(Circle().fill(.black.opacity(0.45)))
                .accessibilityHidden(true)
        } else if state.isPlaying {
            Image(systemName: "waveform")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .padding(10)
                .background(Circle().fill(.black.opacity(0.45)))
                .accessibilityHidden(true)
        }
    }
}

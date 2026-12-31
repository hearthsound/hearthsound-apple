// SPDX-License-Identifier: MPL-2.0
// SongRow: one song row with its lead, title, detail, state marks and menu.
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

/// What a song row shows at its leading edge.
enum SongRowLead: Equatable {
    /// The song's artwork, or a placeholder.
    case artwork
    /// The song's position number in its list.
    case number(Int)
}

/// The second line of a song row.
enum SongRowDetail: Equatable {
    /// The artist line.
    case artist
    /// The album title.
    case album
}

/// The latest feedback of one song row, read by its long-press menu at the
/// moment of a tap, because an open long-press menu keeps the values it was
/// built with.
@MainActor
private final class LiveFeedback {
    /// The feedback the row's song has now.
    var value = Feedback()
}

/// One song row: a button playing the song, with state marks and a menu.
struct SongRow: View {
    /// The song shown.
    let song: Song
    /// The signed-in session.
    let session: SessionModel
    /// The leading edge: artwork or the position number.
    var lead: SongRowLead = .artwork
    /// The second line: artist or album.
    var detail: SongRowDetail = .artist
    /// Whether an in-library or liked song shows the library check mark.
    var showsLibraryMark = false
    /// The action for tapping the row.
    let onPlay: () -> Void
    /// The feedback the long-press menu reads when a tap arrives.
    @State private var live = LiveFeedback()

    /// The row content.
    var body: some View {
        let state = SongRowState.resolve(
            song: song,
            acquisition: session.acquisitions.acquisitions[song.id]
        )
        HStack(spacing: 8) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    SongRowLeadView(song: song, session: session, lead: lead)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title)
                            .lineLimit(1)
                        if let failure = session.actions.failures[song.id] {
                            Text(failure.message)
                                .font(.subheadline)
                                .foregroundStyle(.red)
                                .lineLimit(1)
                        } else {
                            Text(detailText)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    SongStateMark(state: state)
                    marks
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!session.isPlayable(song))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "\(song.title), \(song.artistLine)"))
            .accessibilityValue(Text(state.accessibilityText))
            .accessibilityIdentifier("song.row.\(song.id)")

            Menu {
                menu
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("More", bundle: #bundle))
            .accessibilityIdentifier("song.menu.\(song.id)")
        }
        .onChange(of: song.feedback, initial: true) { _, value in
            live.value = value
        }
        .contextMenu {
            SongMenu(
                session: session,
                id: song.id,
                feedback: song.feedback,
                inLibrary: song.inLibrary,
                albumID: song.albumID,
                artistID: song.artists.first?.id,
                song: song,
                current: { live.value }
            )
        }
    }

    /// The menu shown by the trailing button.
    private var menu: some View {
        SongMenu(
            session: session,
            id: song.id,
            feedback: song.feedback,
            inLibrary: song.inLibrary,
            albumID: song.albumID,
            artistID: song.artists.first?.id,
            song: song
        )
    }

    /// The text of the second line.
    private var detailText: String {
        switch detail {
        case .artist:
            return song.artistLine
        case .album:
            return song.albumTitle ?? ""
        }
    }

    /// The library check mark and opinion symbols after the state symbol.
    @ViewBuilder
    private var marks: some View {
        if showsLibraryMark, song.inLibrary || song.feedback.isLiked {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.secondary)
        }
        if song.feedback.isLiked {
            Image(systemName: "heart.fill")
                .foregroundStyle(.secondary)
        } else if song.feedback.isDisliked {
            Image(systemName: "hand.thumbsdown.fill")
                .foregroundStyle(.secondary)
        }
    }

}

/// The trailing fetch mark of a song row: a cloud when remote, an hourglass while waiting for a source,
/// a ring while acquiring and an exclamation mark when the fetch failed.
struct SongStateMark: View {
    /// The row state to draw.
    let state: SongRowState

    /// The symbol or progress ring for the state.
    var body: some View {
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
                FetchProgressRing(percent: percent)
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

/// A small circular progress ring for a download's percent, with no text.
struct FetchProgressRing: View {
    /// The download's percent, from 0 to 100.
    let percent: Int

    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 18

    /// The track and the filled part of the ring.
    var body: some View {
        let lineWidth = side / 6
        ZStack {
            Circle()
                .stroke(.tertiary, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(.primary, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(lineWidth / 2)
        .frame(width: side, height: side)
        .animation(.linear(duration: 0.3), value: percent)
        .accessibilityHidden(true)
    }

    /// The trimmed fraction of the ring, never quite empty so 0% shows a dot.
    private var progress: CGFloat {
        let fraction = Double(percent) / 100
        return CGFloat(min(max(fraction, 0.001), 1))
    }
}

/// The leading edge of a row: the playing waveform for the current song,
/// otherwise its artwork or position number.
///
/// Reading playback here keeps the playback state out of the row's own body.
private struct SongRowLeadView: View {
    /// The song of the row.
    let song: Song
    /// The signed-in session.
    let session: SessionModel
    /// The lead the row asked for.
    let lead: SongRowLead

    /// The lead view.
    var body: some View {
        if session.playback.currentQueueSong?.id == song.id {
            Image(systemName: "waveform")
                .symbolEffect(
                    .variableColor.iterative,
                    isActive: session.playback.phase == .playing
                )
                .frame(width: 44, height: 44)
        } else {
            switch lead {
            case .artwork:
                ArtworkView(
                    id: song.hasImage ? song.artworkID : nil,
                    symbol: "music.note",
                    loader: session.artwork,
                    pixelSize: 300,
                    side: 44
                )
            case .number(let number):
                Text(verbatim: "\(number)")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
            }
        }
    }
}

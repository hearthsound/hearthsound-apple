// SPDX-License-Identifier: MPL-2.0
// QueueList: the player's queue with played songs, the current song and the upcoming songs.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import SwiftUI

/// Where a queue row sits relative to the current song.
private enum QueueRowPosition {
    /// Before the current song: already played.
    case played
    /// The song that plays now.
    case current
    /// After the current song: plays next.
    case upcoming
}

/// The queue inside the player: played songs dimmed, the current song, and the songs that play next with
/// drag to reorder, swipe to remove and Clear.
struct QueueList: View {
    /// The signed-in session.
    let session: SessionModel
    /// The full-screen frame of the player background, for the section headers.
    var backgroundFrame: CGRect = .zero

    @State private var isScrolling = false

    /// The queue, following the current song unless the listener scrolls.
    var body: some View {
        let playback = session.playback
        let visible = Array(playback.queue.entries.prefix(playback.queue.visibleCount))
        let parts = split(visible, currentIndex: playback.queue.currentIndex)
        let played = parts.played
        let upcoming = parts.upcoming
        let currentEntry = playback.queue.currentEntry
        ScrollViewReader { proxy in
            List {
                if !played.isEmpty {
                    Section {
                        ForEach(played) { entry in
                            row(entry, at: .played)
                                .id(entry.id)
                                .listRowBackground(Color.clear)
                        }
                    } header: {
                        QueueHeader(session: session, backgroundFrame: backgroundFrame) {
                            Text("Played", bundle: #bundle)
                        }
                    }
                    .listSectionSeparator(.hidden)
                }
                if let currentEntry {
                    Section {
                        row(currentEntry, at: .current)
                            .id(currentEntry.id)
                            .listRowBackground(Color.clear)
                    } header: {
                        QueueHeader(session: session, backgroundFrame: backgroundFrame) {
                            if playback.isStationPlaying, let station = playback.station {
                                Text(verbatim: station.title)
                            } else {
                                Text("Now Playing", bundle: #bundle)
                            }
                        }
                    }
                    .listSectionSeparator(.hidden)
                }
                if playback.station?.seed == nil {
                    Section {
                        Toggle(isOn: Binding(
                            get: { session.playback.isAutoplayOn },
                            set: { session.radioPreferences.setAutoplay($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Autoplay", bundle: #bundle)
                                Text("Keep playing similar songs when the queue ends.", bundle: #bundle)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("queue.autoplay")
                        if session.radioPreferences.autoplayFailed {
                            Text("Could not save this setting.", bundle: #bundle)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }
                    .listSectionSeparator(.hidden)
                    .listRowBackground(Color.clear)
                }
                Section {
                    if !upcoming.isEmpty {
                        ForEach(upcoming) { entry in
                            row(entry, at: .upcoming)
                                .id(entry.id)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        playback.removeUpcoming([entry.id])
                                    } label: {
                                        Text("Remove", bundle: #bundle)
                                    }
                                    .tint(.red)
                                }
                                .accessibilityActions {
                                    accessibilityActions(entry, in: upcoming)
                                }
                        }
                        .reorderable()
                        // The reorderable rows draw their own default background; this clears it so the player shows through.
                        .listRowBackground(Color.clear)
                    }
                    if let note = playback.stationNote {
                        stationNote(note)
                    } else if upcoming.isEmpty {
                        emptyUpcoming
                    }
                } header: {
                    upcomingHeader(upcoming)
                }
                .listSectionSeparator(.hidden)
            }
            .listStyle(.plain)
            .pageBottomSpace(endsWithListRow: true)
            .scrollContentBackground(.hidden)
            .onScrollPhaseChange { _, phase, _ in
                switch phase {
                case .tracking, .interacting, .decelerating:
                    isScrolling = true
                case .idle, .animating:
                    isScrolling = false
                @unknown default:
                    isScrolling = false
                }
            }
            .reorderContainer(for: PlaybackController.QueueEntry.self) { difference in
                let before: Int?
                switch difference.destination.position {
                case .before(let id):
                    before = id
                case .end:
                    before = nil
                }
                playback.moveUpcoming(difference.sources, before: before)
            }
            .onAppear {
                scroll(to: currentEntry?.id, proxy: proxy, animated: false)
            }
            .onChange(of: currentEntry?.id) { _, id in
                if !isScrolling {
                    scroll(to: id, proxy: proxy, animated: true)
                }
            }
            .onChange(of: playback.queue.currentIndex) { _, _ in
                if !isScrolling {
                    scroll(to: playback.queue.currentEntry?.id, proxy: proxy, animated: true)
                }
            }
        }
    }

    /// Splits the entries into the songs before the current one and the songs after it.
    ///
    /// - Parameters:
    ///   - entries: All queue entries in order.
    ///   - currentIndex: The index of the current entry, when one plays.
    /// - Returns: The played entries and the upcoming entries.
    private func split(
        _ entries: [PlaybackController.QueueEntry],
        currentIndex: Int?
    ) -> (played: [PlaybackController.QueueEntry], upcoming: [PlaybackController.QueueEntry]) {
        guard let currentIndex, entries.indices.contains(currentIndex) else {
            return ([], [])
        }
        return (Array(entries[..<currentIndex]), Array(entries[(currentIndex + 1)...]))
    }

    /// The upcoming section header with its Clear button.
    ///
    /// - Parameter upcoming: The upcoming entries.
    /// - Returns: The header.
    private func upcomingHeader(_ upcoming: [PlaybackController.QueueEntry]) -> some View {
        QueueHeader(session: session, backgroundFrame: backgroundFrame) {
            HStack {
                Text("Playing Next", bundle: #bundle)
                Spacer()
                if !upcoming.isEmpty {
                    Button(role: .destructive) {
                        session.playback.clearUpcoming()
                    } label: {
                        Text("Clear", bundle: #bundle)
                            .textCase(nil)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .tint(.red)
                    .accessibilityIdentifier("queue.clear")
                }
            }
        }
    }

    /// One queue row: a button playing the song at once, except for the current song.
    ///
    /// - Parameters:
    ///   - entry: The queue entry.
    ///   - position: Where the entry sits in the queue.
    /// - Returns: The row.
    @ViewBuilder
    private func row(_ entry: PlaybackController.QueueEntry, at position: QueueRowPosition) -> some View {
        let menu = SongMenu(
            session: session,
            id: entry.song.id,
            feedback: entry.song.feedback,
            inLibrary: entry.song.inLibrary,
            albumID: entry.song.albumID,
            artistID: entry.song.artists.first?.id,
            song: entry.song,
            onRemoveFromQueue: position == .upcoming ? {
                session.playback.removeUpcoming([entry.id])
            } : nil
        )
        Group {
            if position == .current {
                QueueRow(session: session, entry: entry, position: position)
            } else {
                Button {
                    session.playback.jump(to: entry.id)
                } label: {
                    QueueRow(session: session, entry: entry, position: position)
                }
                .buttonStyle(.plain)
            }
        }
        .contextMenu {
            menu
        }
    }

    /// The VoiceOver actions of an upcoming row: Remove, Move Up and Move Down.
    ///
    /// - Parameters:
    ///   - entry: The row's entry.
    ///   - upcoming: The upcoming entries in order.
    /// - Returns: The actions.
    @ViewBuilder
    private func accessibilityActions(
        _ entry: PlaybackController.QueueEntry,
        in upcoming: [PlaybackController.QueueEntry]
    ) -> some View {
        let playback = session.playback
        Button {
            playback.removeUpcoming([entry.id])
        } label: {
            Text("Remove", bundle: #bundle)
        }
        if let index = upcoming.firstIndex(where: { $0.id == entry.id }) {
            if index > 0 {
                Button {
                    playback.moveUpcoming([entry.id], before: upcoming[index - 1].id)
                } label: {
                    Text("Move Up", bundle: #bundle)
                }
            }
            if index + 1 < upcoming.count {
                let before = index + 2 < upcoming.count ? upcoming[index + 2].id : nil
                Button {
                    playback.moveUpcoming([entry.id], before: before)
                } label: {
                    Text("Move Down", bundle: #bundle)
                }
            }
        }
    }

    /// The note shown under Playing Next for the station state, in place of
    /// "Nothing Up Next".
    ///
    /// - Parameter note: The note to show.
    /// - Returns: The note row.
    @ViewBuilder
    private func stationNote(_ note: PlaybackController.StationNote) -> some View {
        VStack(spacing: 8) {
            switch note {
            case .finding:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Finding more songs", bundle: #bundle)
                        .foregroundStyle(.secondary)
                }
            case .failed:
                Text("Could not find more songs.", bundle: #bundle)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    if case .failed = session.playback.phase {
                        session.playback.retry()
                    } else {
                        session.playback.resumeStation()
                    }
                } label: {
                    Text("Try Again", bundle: #bundle)
                }
                .accessibilityIdentifier("queue.station.retry")
            case .exhausted:
                Text("This station has no more songs.", bundle: #bundle)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            case .playing:
                Text("Songs from this station appear here as they play.", bundle: #bundle)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            case .autoplayReady:
                Text("Autoplay will keep playing similar songs after this.", bundle: #bundle)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            case .autoplayNeedsRepeatOff:
                Text("Autoplay starts when Repeat is off.", bundle: #bundle)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    /// Shown under Playing Next while nothing follows the current song.
    private var emptyUpcoming: some View {
        ContentUnavailableView {
            Label {
                Text("Nothing Up Next", bundle: #bundle)
            } icon: {
                Image(systemName: "text.line.last.and.arrowtriangle.forward")
            }
        } description: {
            Text("Songs you add with Play Next or Play Last show up here.", bundle: #bundle)
        }
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    /// Scrolls the list to one entry.
    ///
    /// - Parameters:
    ///   - id: The entry to show, when any.
    ///   - proxy: The scroll proxy of the list.
    ///   - animated: Whether the scroll is animated.
    private func scroll(to id: Int?, proxy: ScrollViewProxy, animated: Bool) {
        guard let id else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(id, anchor: .center)
            }
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
    }
}

/// A queue section header drawn over the player background, so rows scrolling
/// beneath it disappear behind the header.
private struct QueueHeader<Content: View>: View {
    /// The signed-in session.
    let session: SessionModel
    /// The full-screen frame of the player background in the global coordinate space.
    let backgroundFrame: CGRect
    /// The header content.
    let content: Content

    /// Creates a queue section header.
    ///
    /// - Parameters:
    ///   - session: The signed-in session.
    ///   - backgroundFrame: The full-screen frame of the player background.
    ///   - content: The header content.
    init(session: SessionModel, backgroundFrame: CGRect, @ViewBuilder content: () -> Content) {
        self.session = session
        self.backgroundFrame = backgroundFrame
        self.content = content()
    }

    /// The header with the matching slice of the player background behind it.
    var body: some View {
        content
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background {
                if let song = session.playback.currentQueueSong, !backgroundFrame.isEmpty {
                    PlayerBackgroundSlice(session: session, song: song, full: backgroundFrame)
                }
            }
            .listRowInsets(EdgeInsets())
    }
}

/// One row of the queue: artwork, title, artist, duration and the fetch mark.
private struct QueueRow: View {
    /// The signed-in session.
    let session: SessionModel
    /// The entry the row shows.
    let entry: PlaybackController.QueueEntry
    /// Where the entry sits in the queue.
    let position: QueueRowPosition

    /// The row content.
    var body: some View {
        let song = entry.song
        let state = SongRowState.resolve(
            song: song,
            acquisition: session.acquisitions.acquisitions[song.id]
        )
        HStack(spacing: 12) {
            ArtworkView(
                id: song.hasImage ? song.artworkID : nil,
                symbol: "music.note",
                loader: session.artwork,
                pixelSize: 200,
                side: 44
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(.body)
                    .fontWeight(position == .current ? .semibold : .regular)
                    .lineLimit(1)
                if let failure = failureText {
                    Text(verbatim: failure)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                } else {
                    Text(song.artistLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            SongStateMark(state: state)
            if let duration = song.duration, duration > 0 {
                Text(verbatim: TimeText.string(duration))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .opacity(position == .played ? 0.55 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(state.accessibilityText))
    }

    /// The failure text shown in place of the artist line, when a download or
    /// an action from the row's menu failed.
    private var failureText: String? {
        if let item = session.downloads.items[entry.song.id], case .failed(let failure) = item.state {
            return failure.text
        }
        return session.failureText(for: entry.song.id)
    }
}

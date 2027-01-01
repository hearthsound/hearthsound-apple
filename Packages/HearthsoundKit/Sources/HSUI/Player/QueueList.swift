// SPDX-License-Identifier: MPL-2.0
// QueueList: the player's queue with played songs, the current song and the upcoming songs.
import Foundation
import HSDesign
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

/// The measures of the queue.
private enum QueueLayout {
    /// The side of a row's cover.
    static let cover: CGFloat = 44
    /// The space between a row's cover and its title.
    static let coverSpacing: CGFloat = 12
    /// Where a row's title starts, and the line under the row with it.
    static let titleInset = cover + coverSpacing
}

/// The queue inside the player: played songs dimmed, the current song, and the songs that play next with
/// drag to reorder, swipe to remove and Clear.
struct QueueList: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var isScrolling = false
    /// The upcoming entry whose Remove button is swiped open.
    @State private var swipedEntry: Int?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .headline) private var scaledHeaderHeight: CGFloat = 30

    /// The queue, following the current song unless the listener scrolls.
    var body: some View {
        let playback = session.playback
        let visible = Array(playback.queue.entries.prefix(playback.queue.visibleCount))
        let parts = split(visible, currentIndex: playback.queue.currentIndex)
        let played = parts.played
        let upcoming = parts.upcoming
        let currentEntry = playback.queue.currentEntry
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    if !played.isEmpty {
                        Section {
                            ForEach(played) { entry in
                                row(entry, at: .played, hasSeparator: entry.id != played.last?.id)
                                    .id(entry.id)
                                    .fadesBelowQueueHeader(height: headerHeight)
                            }
                        } header: {
                            QueueHeader(title: Text("Played", bundle: #bundle), height: headerHeight)
                        }
                    }
                    if let currentEntry {
                        Section {
                            row(currentEntry, at: .current)
                                .id(currentEntry.id)
                                .fadesBelowQueueHeader(height: headerHeight)
                            if playback.station?.seed == nil {
                                autoplay
                                    .fadesBelowQueueHeader(height: headerHeight)
                            }
                        } header: {
                            QueueHeader(title: currentTitle, height: headerHeight)
                        }
                    }
                    Section {
                        ForEach(upcoming) { entry in
                            row(entry, at: .upcoming, hasSeparator: entry.id != upcoming.last?.id)
                                .id(entry.id)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        remove(entry)
                                    } label: {
                                        Text("Remove", bundle: #bundle)
                                            // The size a system list gives its swipe buttons.
                                            .font(.footnote)
                                    }
                                    .tint(.red)
                                } onPresentationChanged: { isPresented in
                                    if isPresented {
                                        swipedEntry = entry.id
                                    } else if swipedEntry == entry.id {
                                        swipedEntry = nil
                                    }
                                }
                                .onDisappear {
                                    // A row that leaves the queue while swiped open does not report that it closed.
                                    if swipedEntry == entry.id {
                                        swipedEntry = nil
                                    }
                                }
                                .accessibilityActions {
                                    accessibilityActions(entry, in: upcoming)
                                }
                                .fadesBelowQueueHeader(height: headerHeight)
                        }
                        .reorderable()
                        if let note = playback.stationNote {
                            stationNote(note)
                                .fadesBelowQueueHeader(height: headerHeight)
                        } else if upcoming.isEmpty {
                            emptyUpcoming
                                .fadesBelowQueueHeader(height: headerHeight)
                        }
                    } header: {
                        QueueHeader(title: Text("Playing Next", bundle: #bundle), height: headerHeight) {
                            if !upcoming.isEmpty {
                                clearButton
                            }
                        }
                    }
                }
            }
            .swipeActionsContainer()
            .pageBottomSpace()
            .fadesAtEdges(.bottom)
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

    /// The height of every section header: that of a row, and more when the title's text is large.
    private var headerHeight: CGFloat {
        max(PageRowLayout.minHeight, scaledHeaderHeight)
    }

    /// The Autoplay switch, with the reason under it when the setting could not be saved.
    private var autoplay: some View {
        VStack(alignment: .leading, spacing: 8) {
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
            .tint(Color.hsRunning)
            // The system draws the switch 2 points wider than its frame.
            .padding(.trailing, 2)
            .accessibilityIdentifier("queue.autoplay")
            if session.radioPreferences.autoplayFailed {
                Text("Could not save this setting.", bundle: #bundle)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .pageRow(horizontal: PlayerLayout.margin)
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

    /// The title of the current song's section: the station that plays, or Now Playing.
    private var currentTitle: Text {
        if session.playback.isStationPlaying, let station = session.playback.station {
            Text(verbatim: station.title)
        } else {
            Text("Now Playing", bundle: #bundle)
        }
    }

    /// The button that removes every upcoming song.
    private var clearButton: some View {
        Button(role: .destructive) {
            withAnimation {
                session.playback.clearUpcoming()
            }
        } label: {
            Text("Clear", bundle: #bundle)
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .tint(.red)
        .accessibilityIdentifier("queue.clear")
    }

    /// One queue row: a button playing the song at once, except for the current song.
    ///
    /// - Parameters:
    ///   - entry: The queue entry.
    ///   - position: Where the entry sits in the queue.
    ///   - hasSeparator: Whether a line separates the row from the next one.
    /// - Returns: The row.
    @ViewBuilder
    private func row(
        _ entry: PlaybackController.QueueEntry,
        at position: QueueRowPosition,
        hasSeparator: Bool = false
    ) -> some View {
        let content = QueueRow(session: session, entry: entry, position: position)
            .pageRow(horizontal: PlayerLayout.margin)
            .pageRowSeparator(
                hasSeparator,
                leading: PlayerLayout.margin + QueueLayout.titleInset,
                trailing: PlayerLayout.margin
            )
            .contentShape(Rectangle())
        Group {
            if position == .current {
                content
            } else {
                Button {
                    // As in a system list, a tap while a row is swiped open only closes it.
                    guard swipedEntry == nil else { return }
                    session.playback.jump(to: entry.id)
                } label: {
                    content
                }
                .buttonStyle(.plain)
            }
        }
        .contextMenu {
            SongMenu(
                session: session,
                song: entry.song,
                removeTitle: "Remove from Queue",
                onRemove: position == .upcoming ? { remove(entry) } : nil
            )
        } preview: {
            QueueRow(session: session, entry: entry, position: position)
                .padding(PageRowLayout.vertical)
        }
    }

    /// Removes an upcoming entry, and lets the entries below it move up.
    ///
    /// - Parameter entry: The entry to remove.
    private func remove(_ entry: PlaybackController.QueueEntry) {
        withAnimation {
            session.playback.removeUpcoming([entry.id])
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
            remove(entry)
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
        .pageRow(horizontal: PlayerLayout.margin)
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
    }

    /// Scrolls the list to one entry.
    ///
    /// The entry goes to the middle. With accessibility text sizes the queue is hardly taller than a header and
    /// two rows, so the entry goes lower there, clear of the pinned header.
    ///
    /// - Parameters:
    ///   - id: The entry to show, when any.
    ///   - proxy: The scroll proxy of the list.
    ///   - animated: Whether the scroll is animated.
    private func scroll(to id: Int?, proxy: ScrollViewProxy, animated: Bool) {
        guard let id else { return }
        withAnimation(animated ? .easeInOut(duration: 0.25) : nil) {
            proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: dynamicTypeSize.isAccessibilitySize ? 0.8 : 0.5))
        }
    }
}

/// The header of a queue section. It stays pinned at the top while its songs scroll.
///
/// The header has no background of its own, so the player background shows through it. The rows keep out of
/// its way instead, with ``SwiftUI/View/fadesBelowQueueHeader(height:)``.
private struct QueueHeader<Accessory: View>: View {
    /// The title of the section.
    let title: Text
    /// The header's height, the same for every section.
    let height: CGFloat
    /// The button at the trailing edge, when the section has one.
    @ViewBuilder var accessory: Accessory

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// The title over the full width of the queue.
    var body: some View {
        HStack {
            title
                .font(.headline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                // At the largest text sizes the title would not fit next to the button.
                .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 0.6 : 1)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            accessory
                .fixedSize()
        }
        .padding(.horizontal, PlayerLayout.margin)
        .frame(height: height)
        // Takes the touches over the whole header, so none reaches the hidden row behind it.
        .contentShape(Rectangle())
    }
}

extension QueueHeader where Accessory == EmptyView {
    /// Creates a header that has only a title.
    ///
    /// - Parameters:
    ///   - title: The title of the section.
    ///   - height: The header's height.
    init(title: Text, height: CGFloat) {
        self.init(title: title, height: height) { EmptyView() }
    }
}

private extension View {
    /// Fades a row of the queue out as it scrolls up to the pinned header, and hides the part behind the header.
    ///
    /// A row that rests below the header is not faded. The fade grows while the empty space at the top of the
    /// row slides under the header, and is complete when the row's content gets there. A row lifted out of the
    /// queue by dragging is drawn whole.
    ///
    /// - Parameter height: The height of the pinned header.
    /// - Returns: The view, masked by its place in the scroll view.
    func fadesBelowQueueHeader(height: CGFloat) -> some View {
        mask {
            GeometryReader { proxy in
                if let queue = proxy.bounds(of: .scrollView(axis: .vertical)) {
                    let covered = queue.minY + height
                    let end = covered + min(max(covered, 0), PageRowLayout.vertical)
                    LinearGradient(
                        colors: [.clear, .black],
                        startPoint: UnitPoint(x: 0.5, y: (end - PlayerLayout.fade) / proxy.size.height),
                        endPoint: UnitPoint(x: 0.5, y: end / proxy.size.height)
                    )
                } else {
                    Color.black
                }
            }
        }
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
        HStack(spacing: QueueLayout.coverSpacing) {
            ArtworkView(
                id: song.hasImage ? song.artworkID : nil,
                symbol: "music.note",
                loader: session.artwork,
                pixelSize: 200,
                side: QueueLayout.cover
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(.body)
                    .fontWeight(position == .current ? .semibold : .regular)
                    .lineLimit(1)
                if let failure = session.songFailureText(for: song.id) {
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
}

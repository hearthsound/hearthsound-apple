// SPDX-License-Identifier: MPL-2.0
// PlayerView: the full-screen player with artwork, scrubber, controls, like, menu and AirPlay.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// The full-screen player for the current queue song: the cover over its own
/// blurred artwork, the song info, the scrubber, the controls and the bottom row.
struct PlayerView: View {
    /// The signed-in session.
    let session: SessionModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(Router.self) private var router
    @State private var showDetails = false
    @State private var panel: Panel

    /// Which panel the player shows under the header.
    enum Panel {
        /// The large cover with the song info.
        case artwork
        /// The lyrics.
        case lyrics
        /// The queue.
        case queue
    }

    /// Creates the player.
    ///
    /// - Parameters:
    ///   - session: The signed-in session.
    ///   - panel: The panel shown first.
    init(session: SessionModel, panel: Panel = .artwork) {
        self.session = session
        _panel = State(initialValue: panel)
    }

    /// The background and the layout for the current song.
    var body: some View {
        ZStack {
            if let song = session.playback.currentQueueSong {
                PlayerBackground(session: session, song: song)
                if verticalSizeClass == .compact {
                    landscapeLayout(song)
                } else if dynamicTypeSize.isAccessibilitySize {
                    accessibilityLayout(song)
                } else {
                    portraitLayout(song)
                }
            } else {
                plainBackground
            }
        }
        .sheet(item: Bindable(router).addition) { addition in
            AddToPlaylistSheet(session: session, addition: addition)
        }
    }

    /// The plain system background shown when the queue is empty.
    private var plainBackground: some View {
        #if canImport(UIKit)
        Color(uiColor: .systemBackground).ignoresSafeArea()
        #else
        Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
        #endif
    }

    /// The upright layout: header, cover or queue, info and the controls at the bottom.
    ///
    /// - Parameter song: The current song.
    /// - Returns: The layout.
    private func portraitLayout(_ song: Song) -> some View {
        GeometryReader { proxy in
            let side = max(min(proxy.size.width - 72, proxy.size.height * 0.4), 120)
            VStack(spacing: 0) {
                Group {
                    header
                    if panel == .artwork {
                        Spacer(minLength: 8)
                        artwork(song, side: side)
                        Spacer(minLength: 8)
                        info(song)
                        Spacer(minLength: 12)
                    } else {
                        compactHeader(song)
                            .padding(.top, 4)
                    }
                }
                .padding(.horizontal, PlayerLayout.margin)
                if panel != .artwork {
                    panelView(panel)
                }
                bottom(song)
                    .padding(.horizontal, PlayerLayout.margin)
            }
            .padding(.top, 4)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The landscape layout: a column on the left and the rest on the right.
    ///
    /// The left column holds the cover, or the queue when it is open; the right holds the header, the song
    /// info and the controls. With accessibility text sizes the right column scrolls, so the answers fit.
    ///
    /// - Parameter song: The current song.
    /// - Returns: The layout.
    @ViewBuilder
    private func landscapeLayout(_ song: Song) -> some View {
        GeometryReader { proxy in
            let column = min(proxy.size.width * 0.42, 360)
            HStack(spacing: 0) {
                if panel == .artwork {
                    artwork(song, side: max(min(proxy.size.height - 48, proxy.size.width * 0.4), 100),
                            draggable: !dynamicTypeSize.isAccessibilitySize)
                        .padding(.horizontal, PlayerLayout.margin)
                } else {
                    panelView(panel)
                }
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        ScrollView {
                            VStack(spacing: 10) {
                                header
                                if panel == .artwork {
                                    info(song, draggable: false)
                                } else {
                                    compactHeader(song)
                                }
                                bottom(song)
                            }
                        }
                    } else {
                        VStack(spacing: 10) {
                            header
                            if panel == .artwork {
                                info(song)
                            } else {
                                compactHeader(song)
                            }
                            Spacer(minLength: 0)
                            bottom(song)
                        }
                    }
                }
                .frame(width: panel == .queue ? column : nil)
                .padding(.trailing, PlayerLayout.margin)
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The accessibility-size layout: everything stacked in a scroll view with a smaller cover.
    ///
    /// With the queue open, the list scrolls itself and fills the height.
    ///
    /// - Parameter song: The current song.
    /// - Returns: The layout.
    @ViewBuilder
    private func accessibilityLayout(_ song: Song) -> some View {
        if panel != .artwork {
            VStack(spacing: 12) {
                Group {
                    header
                    compactHeader(song)
                }
                .padding(.horizontal, PlayerLayout.margin)
                panelView(panel)
                bottom(song)
                    .padding(.horizontal, PlayerLayout.margin)
            }
            .padding(.top, 4)
            .padding(.bottom, 24)
        } else {
            ScrollView {
                VStack(spacing: 20) {
                    header
                    artwork(song, side: 200, draggable: false)
                    info(song, draggable: false)
                    bottom(song)
                }
                .padding(.horizontal, PlayerLayout.margin)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
        }
    }

    /// The panel shown in place of the cover: the lyrics or the queue.
    ///
    /// - Parameter panel: The panel to show.
    /// - Returns: The panel view.
    @ViewBuilder
    private func panelView(_ panel: Panel) -> some View {
        switch panel {
        case .lyrics:
            LyricsView(session: session)
                .id(session.playback.queue.currentEntry?.id)
        case .queue:
            QueueList(session: session)
        case .artwork:
            EmptyView()
        }
    }

    /// The compact header shown with a panel open: small artwork, title, artist and heart.
    ///
    /// - Parameter song: The current song.
    /// - Returns: The header row.
    private func compactHeader(_ song: Song) -> some View {
        HStack(spacing: 12) {
            ArtworkView(
                id: song.hasImage ? song.artworkID : nil,
                symbol: "music.note",
                loader: session.artwork,
                pixelSize: 128,
                side: 56
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(.headline)
                    .lineLimit(1)
                    .accessibilityIdentifier("player.title")
                if let failure = session.failureText(for: song.id) {
                    Text(verbatim: failure)
                        .font(.subheadline)
                        .foregroundStyle(Color.hsFailed)
                        .lineLimit(1)
                } else if let status = session.playback.statusText {
                    Text(verbatim: status)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityIdentifier("player.status")
                } else {
                    Text(song.artistLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            likeButton(song)
        }
    }

    /// The top row with the close chevron.
    private var header: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Close", bundle: #bundle))
            .accessibilityIdentifier("player.close")
            Spacer()
        }
    }

    /// The cover, shrinking slightly while paused and dragging down to close.
    ///
    /// - Parameters:
    ///   - song: The current song.
    ///   - side: The side length in points.
    ///   - draggable: Whether pulling it down closes the player.
    /// - Returns: The artwork view.
    private func artwork(_ song: Song, side: CGFloat, draggable: Bool = true) -> some View {
        let isRequested = session.playback.isPlayRequested
        return ArtworkView(
            id: song.hasImage ? song.artworkID : nil,
            symbol: "music.note",
            loader: session.artwork,
            pixelSize: 600,
            side: side
        )
        .shadow(color: .black.opacity(0.25), radius: 20, y: 10)
        .scaleEffect(isRequested ? 1 : 0.94)
        .animation(.spring(duration: 0.35), value: isRequested)
        .contentShape(Rectangle())
        .modifier(DismissDragModifier(isEnabled: draggable, drag: dismissDrag))
        .accessibilityIdentifier("player.artwork")
    }

    /// The title, artist or failed like, status, like button and More menu.
    ///
    /// - Parameters:
    ///   - song: The current song.
    ///   - draggable: Whether pulling it down closes the player.
    /// - Returns: The info row.
    private func info(_ song: Song, draggable: Bool = true) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                if session.playback.isStationPlaying, let station = session.playback.station {
                    stationLine(station)
                }
                Text(song.title)
                    .font(.title3)
                    .fontWeight(.semibold)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .accessibilityIdentifier("player.title")
                if let failure = session.failureText(for: song.id) {
                    Text(verbatim: failure)
                        .font(.subheadline)
                        .foregroundStyle(Color.hsFailed)
                        .lineLimit(2)
                } else {
                    Text(song.artistLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let status = session.playback.statusText {
                    Text(verbatim: status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityIdentifier("player.status")
                }
            }
            Spacer(minLength: 8)
            likeButton(song)
            moreMenu(song)
        }
        .contentShape(Rectangle())
        .modifier(DismissDragModifier(isEnabled: draggable, drag: dismissDrag))
    }

    /// The station line above the title: the radio symbol and the station
    /// title, opening the seed's page for an artist, album or playlist.
    ///
    /// - Parameter station: The station that plays.
    /// - Returns: The station line.
    private func stationLine(_ station: StationSession) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .accessibilityHidden(true)
            if let route = stationRoute(station.seed) {
                Button {
                    router.open(route)
                } label: {
                    Text(station.title)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("player.station")
            } else {
                Text(station.title)
                    .lineLimit(1)
                    .accessibilityIdentifier("player.station")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    /// The page a station title opens: its artist, album or playlist seed.
    ///
    /// - Parameter seed: The station seed.
    /// - Returns: The route, or nil when the seed has no page.
    private func stationRoute(_ seed: StationSeed?) -> Route? {
        switch seed {
        case .artist(let id): return .artist(id)
        case .album(let id): return .album(id)
        case .playlist(let id): return .playlist(id)
        case .track, .genre, .none: return nil
        }
    }

    /// The like toggle, filled red while liked.
    ///
    /// - Parameter song: The current song.
    /// - Returns: The like button.
    private func likeButton(_ song: Song) -> some View {
        let isLiked = song.feedback.isLiked
        return Button {
            session.actions.toggleLike(id: song.id, feedback: song.feedback)
        } label: {
            Image(systemName: isLiked ? "heart.fill" : "heart")
                .font(.title3)
                .foregroundStyle(isLiked ? Color.red : Color.primary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(isLiked ? "Remove Like" : "Like", bundle: #bundle))
        .accessibilityIdentifier("player.like")
    }

    /// The More menu with the shared song actions.
    ///
    /// - Parameter song: The current song.
    /// - Returns: The menu button.
    private func moreMenu(_ song: Song) -> some View {
        Menu {
            SongMenu(session: session, song: song)
        } label: {
            Image(systemName: "ellipsis")
                .font(.title3)
                .foregroundStyle(Color.primary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("More", bundle: #bundle))
        .accessibilityIdentifier("player.more")
    }

    /// The scrubber, the controls, the failure Details button and the bottom row.
    ///
    /// - Parameter song: The current song.
    /// - Returns: The bottom section.
    private func bottom(_ song: Song) -> some View {
        VStack(spacing: 10) {
            PlayerScrubber(session: session)
            PlayerControls(session: session)
            if let details = session.playback.failureDetailText {
                Button {
                    showDetails = true
                } label: {
                    Text("Details", bundle: #bundle)
                        .font(.footnote)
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
            actionsRow
        }
    }

    /// The bottom row of the player: the AirPlay picker centered, the lyrics toggle leading and the queue toggle trailing.
    private var actionsRow: some View {
        ZStack {
            #if os(iOS)
            AirPlayButton()
                .frame(width: 44, height: 44)
                .accessibilityIdentifier("player.airPlay")
            #endif
            HStack(spacing: 0) {
                Button {
                    panel = panel == .lyrics ? .artwork : .lyrics
                } label: {
                    Image(systemName: "quote.bubble")
                        .font(.body)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(panel == .lyrics ? Color.hsRunning : Color.primary)
                .accessibilityLabel(Text("Lyrics", bundle: #bundle))
                .accessibilityIdentifier("player.lyrics")
                Spacer(minLength: 0)
                Button {
                    panel = panel == .queue ? .artwork : .queue
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.body)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(panel == .queue ? Color.hsRunning : Color.primary)
                .accessibilityLabel(Text("Queue", bundle: #bundle))
                .accessibilityIdentifier("player.queue")
            }
        }
    }

    /// Closes the player when the view is pulled down far enough.
    private var dismissDrag: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                if value.translation.height > 100 {
                    dismiss()
                }
            }
    }
}

/// Adds the pull-down gesture that closes the player, when the layout allows it.
private struct DismissDragModifier<Drag: Gesture>: ViewModifier {
    /// Whether pulling down closes the player.
    let isEnabled: Bool
    /// The gesture that recognizes the pull.
    let drag: Drag

    /// The content, with the pull gesture while enabled.
    ///
    /// - Parameter content: The content.
    /// - Returns: The content with or without the gesture.
    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.gesture(drag)
        } else {
            content
        }
    }
}

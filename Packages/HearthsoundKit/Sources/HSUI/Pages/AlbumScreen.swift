// SPDX-License-Identifier: MPL-2.0
// AlbumScreen: one album's page with its header, tracklist and more-by-artist shelf.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// One album's page.
struct AlbumScreen: View {
    /// The signed-in session.
    let session: SessionModel
    /// The album's client id.
    let albumID: String

    @State private var part: LibraryPart<AlbumDetail>
    @State private var playError: HSError?

    /// Creates the page and its part.
    init(session: SessionModel, albumID: String) {
        self.session = session
        self.albumID = albumID
        _part = State(initialValue: LibraryPart<AlbumDetail>(
            isComplete: { $0.isComplete },
            stream: { [library = session.library] in
                library.page(AlbumDetail.self, key: .album(albumID))
            },
            refresh: { [sync = session.sync] in
                await sync.refresh(.album(albumID))
            }
        ))
    }

    /// The album detail once loaded.
    private var detail: AlbumDetail? {
        if case .content(let value) = part.phase {
            return value
        }
        return nil
    }

    /// The page.
    var body: some View {
        // Read the phase here so a stored change re-evaluates the body and the
        // toolbar along with it.
        let detail = self.detail
        PartView(
            session: session,
            part: part,
            notFoundTitle: "Album Not Found",
            notFoundMessage: "It may have been removed, or the link is wrong."
        ) { value in
            AlbumContent(session: session, detail: value, playError: $playError)
        }
        .navigationTitle(Text("Album", bundle: #bundle))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let detail {
                EntityToolbar(
                    session: session,
                    id: detail.id,
                    feedback: detail.feedback,
                    inLibrary: detail.inLibrary,
                    collection: .album(detail.id),
                    onFailure: { playError = $0 }
                )
            }
        }
        .connectionStatus(session)
        .onChange(of: session.entityRevisions[albumID] ?? 0) { _, _ in
            if let detail, !detail.isComplete {
                refreshAfterEntityUpdate()
            }
        }
    }

    /// Refreshes the page 300 milliseconds after the indexer announced more data.
    private func refreshAfterEntityUpdate() {
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            await part.refresh()
        }
    }
}

/// One loaded album page: the header, the tracklist, the footer and the shelf.
private struct AlbumContent: View {
    let session: SessionModel
    let detail: AlbumDetail
    @Binding var playError: HSError?

    @State private var songs: [Song] = []

    /// The page content.
    var body: some View {
        let more = Array(detail.moreByArtist.prefix(12))
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                PageHeader(
                    title: detail.title,
                    artist: detail.artists.first,
                    subtitle: PageFormat.releaseDetails(detail),
                    message: message,
                    radio: HeaderRadio(
                        isStarting: session.stations.isStarting(.album(detail.id)),
                        isEnabled: session.isServerReachable,
                        start: {
                            Task { await session.stations.start(.album(detail.id)) }
                        }
                    ),
                    playable: playable,
                    onPlay: { play(shuffled: false) },
                    onShuffle: { play(shuffled: true) }
                ) {
                    ArtworkView(
                        id: detail.id,
                        symbol: "square.stack",
                        loader: session.artwork,
                        pixelSize: 600,
                        side: 240
                    )
                }
                .pageRow()
                if songs.isEmpty {
                    if detail.isComplete {
                        Text("This album has no songs.", bundle: #bundle)
                            .foregroundStyle(.secondary)
                            .pageRow()
                    } else {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                        .pageRow()
                    }
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                            SongRow(
                                song: song,
                                session: session,
                                lead: .number(index + 1),
                                showsLibraryMark: true,
                                isPageRow: true
                            ) {
                                session.playback.play(
                                    songs,
                                    startingAt: index,
                                    shuffled: false,
                                    source: .album(detail.id)
                                )
                            }
                            .pageRowSeparator(index < songs.count - 1, leading: SongRow.titleEdge)
                        }
                        Text(verbatim: footerText)
                            .pageRow()
                    }
                }
                if !more.isEmpty {
                    Shelf(title: moreTitle, route: artistRoute) {
                        ForEach(more) { album in
                            AlbumCardLink(
                                session: session,
                                album: album,
                                title: album.title,
                                subtitle: album.artistLine,
                                showsLibraryMark: true
                            )
                        }
                    }
                }
            }
        }
        .pageBottomSpace(endsWithListRow: more.isEmpty)
        .task(id: detail.id) {
            for await list in session.library.songStream(in: .album(detail.id)) {
                songs = list ?? []
            }
        }
    }

    /// Whether Play and Shuffle may start playback.
    private var playable: Bool {
        songs.contains { session.canPlayNow($0) }
    }

    /// The message under the buttons: a failed change first, then a failed play.
    private var message: String? {
        session.failureText(for: detail.id) ?? playFailureText(playError)
    }

    /// The footer with the song count and the rounded-up minutes.
    private var footerText: String {
        let countText = String(localized: "\(songs.count) songs", bundle: #bundle)
        let duration = detail.duration ?? songs.compactMap(\.duration).reduce(0, +)
        guard duration > 0 else { return countText }
        return "\(countText) - \(minuteTotal(duration)) min"
    }

    /// The "More by" shelf title.
    private var moreTitle: String {
        if detail.artistLine.isEmpty {
            return String(localized: "More by this artist", bundle: #bundle)
        }
        return String(
            format: String(localized: "More by %@", bundle: #bundle),
            detail.artistLine
        )
    }

    /// The route the "More by" title opens, when the album credits an artist.
    private var artistRoute: Route? {
        guard let artist = detail.artists.first, !artist.id.isEmpty else { return nil }
        return .artist(artist.id)
    }

    /// Starts or shuffles the album.
    private func play(shuffled: Bool) {
        Task {
            playError = nil
            playError = await session.play(.album(detail.id), shuffled: shuffled)
        }
    }
}

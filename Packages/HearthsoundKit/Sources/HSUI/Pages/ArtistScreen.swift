// SPDX-License-Identifier: MPL-2.0
// ArtistScreen: one artist's page with biography, links, top songs, albums and similar artists.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// One artist's page.
struct ArtistScreen: View {
    /// The signed-in session.
    let session: SessionModel
    /// The artist's client id.
    let artistID: String

    @State private var part: LibraryPart<ArtistDetail>
    @State private var playError: HSError?

    /// Creates the page and its part.
    init(session: SessionModel, artistID: String) {
        self.session = session
        self.artistID = artistID
        _part = State(initialValue: LibraryPart<ArtistDetail>(
            isComplete: { $0.isComplete },
            stream: { [library = session.library] in
                library.page(ArtistDetail.self, key: .artist(artistID))
            },
            refresh: { [sync = session.sync] in
                await sync.refresh(.artist(artistID))
            }
        ))
    }

    /// The artist detail once loaded.
    private var detail: ArtistDetail? {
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
            notFoundTitle: "Artist Not Found",
            notFoundMessage: "It may have been removed, or the link is wrong."
        ) { value in
            ArtistContent(session: session, detail: value, playError: $playError)
        }
        .navigationTitle(Text("Artist", bundle: #bundle))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let detail {
                EntityToolbar(
                    session: session,
                    id: detail.id,
                    feedback: detail.feedback,
                    inLibrary: detail.inLibrary,
                    collection: .artist(detail.id),
                    onFailure: { playError = $0 }
                )
            }
        }
        .connectionStatus(session)
        .onChange(of: session.entityRevisions[artistID] ?? 0) { _, _ in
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

/// One loaded artist page.
private struct ArtistContent: View {
    let session: SessionModel
    let detail: ArtistDetail
    @Binding var playError: HSError?

    @State private var topSongs: [Song] = []

    @Environment(Router.self) private var router

    /// The page content.
    var body: some View {
        let links = PageFormat.artistLinks(detail.links)
        let albums = PageFormat.discography(detail.albums)
        let similar = Array(detail.similarArtists.prefix(12))
        let biography = detail.biography ?? ""
        let isEmpty = detail.isComplete
            && topSongs.isEmpty
            && albums.isEmpty
            && similar.isEmpty
            && biography.isEmpty
            && links.isEmpty
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                PageHeader(
                    title: detail.name,
                    message: message,
                    radio: HeaderRadio(
                        isStarting: session.stations.isStarting(.artist(detail.id)),
                        isEnabled: session.isServerReachable,
                        start: {
                            Task { await session.stations.start(.artist(detail.id)) }
                        }
                    ),
                    playable: playable,
                    onPlay: { play(shuffled: false) },
                    onShuffle: { play(shuffled: true) }
                ) {
                    ArtworkView(
                        id: detail.id,
                        symbol: "music.mic",
                        loader: session.artwork,
                        pixelSize: 600,
                        side: 200,
                        isCircle: true
                    )
                }
                .pageRow()
                if isEmpty {
                    Text("Nothing by this artist yet.", bundle: #bundle)
                        .foregroundStyle(.secondary)
                        .pageRow()
                }
                if !biography.isEmpty {
                    BiographyText(text: biography)
                        .pageRow()
                }
                if !links.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(links, id: \.url) { link in
                            if let url = URL(string: link.url) {
                                Link(destination: url) {
                                    HStack {
                                        Text(verbatim: link.label)
                                        Spacer()
                                        Image(systemName: "arrow.up.right")
                                            .foregroundStyle(.secondary)
                                    }
                                    .pageRow()
                                    .contentShape(Rectangle())
                                }
                                .pageRowSeparator(link.url != links.last?.url)
                            }
                        }
                    }
                }
                if !topSongs.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Button {
                            router.open(.topSongs(artistID: detail.id, name: detail.name))
                        } label: {
                            HStack(spacing: 4) {
                                Text("Top Songs", bundle: #bundle)
                                    .font(.title3)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.primary)
                                Image(systemName: "chevron.right")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .pageRow()
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        ForEach(Array(topSongs.enumerated()), id: \.element.id) { index, song in
                            SongRow(
                                song: song,
                                session: session,
                                detail: .album,
                                showsLibraryMark: true,
                                isPageRow: true
                            ) {
                                session.playback.play(
                                    topSongs,
                                    startingAt: index,
                                    shuffled: nil,
                                    source: .track(song.id)
                                )
                            }
                            .pageRowSeparator(index < topSongs.count - 1, leading: SongRow.titleEdge)
                        }
                    }
                }
                if !albums.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Text("Albums", bundle: #bundle)
                            .font(.title3)
                            .fontWeight(.semibold)
                            .pageRow()
                        AlbumGridCells(
                            session: session,
                            albums: albums,
                            showsLibraryMark: true,
                            subtitle: PageFormat.artistAlbumSubtitle
                        )
                        .pageRow()
                    }
                }
                if !similar.isEmpty {
                    Shelf(title: String(localized: "Similar Artists", bundle: #bundle)) {
                        ForEach(similar) { artist in
                            ArtistCardLink(
                                session: session,
                                artist: artist,
                                showsLibraryMark: true
                            )
                        }
                    }
                }
            }
        }
        .pageBottomSpace(endsWithListRow: similar.isEmpty)
        .task(id: detail.id) {
            for await list in session.library.songStream(in: .artistPreview(detail.id)) {
                topSongs = list ?? []
            }
        }
    }

    /// Whether Play and Shuffle may start playback.
    private var playable: Bool {
        !topSongs.isEmpty || !detail.albums.isEmpty
    }

    /// The message under the buttons: a failed change first, then a failed play.
    private var message: String? {
        session.failureText(for: detail.id) ?? playFailureText(playError)
    }

    /// Starts or shuffles the artist's songs.
    private func play(shuffled: Bool) {
        Task {
            playError = nil
            playError = await session.play(.artist(detail.id), shuffled: shuffled)
        }
    }
}

/// The artist biography, cut at four lines with a More button only when text
/// is left over.
private struct BiographyText: View {
    /// The biography text.
    let text: String

    @State private var isExpanded = false
    @State private var shownHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0

    /// The shown text and, when it is cut off, the More button.
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: text)
                .font(.subheadline)
                .lineLimit(isExpanded ? nil : 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.size.height
                } action: { height in
                    shownHeight = height
                }
                .background(alignment: .top) {
                    Text(verbatim: text)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .accessibilityHidden(true)
                        .onGeometryChange(for: CGFloat.self) { geometry in
                            geometry.size.height
                        } action: { height in
                            fullHeight = height
                        }
                }
            if !isExpanded, fullHeight > shownHeight + 1 {
                Button {
                    isExpanded = true
                } label: {
                    Text("More", bundle: #bundle)
                        .font(.subheadline)
                }
            }
        }
    }
}

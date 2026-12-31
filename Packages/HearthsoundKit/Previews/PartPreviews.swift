// SPDX-License-Identifier: MPL-2.0
// PartPreviews: the shared song rows in every state, the album, artist and playlist cards, mosaics, the fetch progress
// ring and the design buttons.
import Foundation
import HSDesign
import HSEvents
import HSModel
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// One sample row of the song rows preview.
private struct RowSample: Identifiable, Sendable {
    /// The song shown.
    let song: Song
    /// The leading edge.
    var lead: SongRowLead = .artwork
    /// The second line.
    var detail: SongRowDetail = .artist
    /// Whether the library check mark shows.
    var showsLibraryMark = false
    /// The song's client id.
    var id: String {
        song.id
    }
}

/// A sample song for one row.
///
/// - Parameters:
///   - id: The song's client id.
///   - title: The song title.
///   - availability: Whether the server holds the song.
///   - inLibrary: Whether the library holds the song.
///   - feedback: The listener's opinion.
///   - albumID: The album id whose cover shows.
/// - Returns: The song.
private func rowSong(
    _ id: String,
    title: String,
    availability: Availability = .local,
    inLibrary: Bool = true,
    feedback: Feedback = Feedback(),
    albumID: String = "al_1"
) -> Song {
    Song(
        id: id,
        title: title,
        artists: [ArtistCredit(id: "ar_1", name: "Sample Artist")],
        albumID: albumID,
        albumTitle: "Sample Album 1",
        duration: 200,
        availability: availability,
        inLibrary: inLibrary,
        hasImage: true,
        feedback: feedback
    )
}

/// The rows of the song rows preview, one for each state a row can show.
private enum PartRows {
    /// The song that plays now.
    static let playing = rowSong("tr_playing", title: "Playing Now")

    /// Every row in display order.
    static let rows: [RowSample] = [
        RowSample(song: rowSong("tr_stored", title: "Stored on the Server")),
        RowSample(song: rowSong("tr_remote_row", title: "Not on the Server", availability: .remote)),
        RowSample(song: rowSong("tr_waiting", title: "Waiting for a Source", availability: .remote)),
        RowSample(song: rowSong("tr_searching", title: "Searching Sources", availability: .remote)),
        RowSample(song: rowSong("tr_downloading", title: "Downloading", availability: .remote)),
        RowSample(song: rowSong("tr_unavailable", title: "Unavailable", availability: .unavailable)),
        RowSample(song: rowSong("tr_liked", title: "Liked", feedback: Feedback(isLiked: true))),
        RowSample(song: rowSong("tr_disliked", title: "Disliked", feedback: Feedback(isDisliked: true))),
        RowSample(song: rowSong("tr_library", title: "In the Library"), showsLibraryMark: true),
        RowSample(song: playing),
        RowSample(
            song: rowSong("tr_numbered", title: "Numbered", albumID: "al_3"),
            lead: .number(3),
            detail: .album,
            showsLibraryMark: true
        ),
        RowSample(song: rowSong("tr_long_row", title: Samples.longSong.title)),
        RowSample(song: rowSong("tr_fail", title: "Failed Like")),
    ]
}

/// The server of the rows preview: playback answers like the sample server, but a like fails.
private let rowsServer = PreviewServer.answering { request in
    if request.path.hasSuffix("/rest/hsSetFeedback") {
        return SampleServer.json("{}", status: 500)
    }
    return SampleServer.answer(request)
}

#Preview("Song Rows") {
    PreviewSession(server: rowsServer, prepare: { session, engine in
        let acquisitions = [
            Acquisition(id: "ac_waiting", targetID: "tr_waiting", state: .queued, awaitingSource: true),
            Acquisition(id: "ac_searching", targetID: "tr_searching", state: .searching),
            Acquisition(id: "ac_downloading", targetID: "tr_downloading", state: .downloading, percent: 42),
        ]
        for acquisition in acquisitions {
            session.acquisitions.apply(.acquisitionUpdated(acquisition))
        }
        await SamplePlayback.startPlaying(session, engine, songs: [PartRows.playing], at: 40)
        session.actions.toggleLike(id: "tr_fail", feedback: Feedback())
        await SamplePlayback.waitUntil { session.actions.failures["tr_fail"] != nil }
    }) { session in
        List {
            ForEach(PartRows.rows) { row in
                SongRow(
                    song: row.song,
                    session: session,
                    lead: row.lead,
                    detail: row.detail,
                    showsLibraryMark: row.showsLibraryMark,
                    onPlay: {}
                )
            }
        }
        .listStyle(.plain)
    }
}

#Preview("Cards") {
    PreviewSession(chrome: .none, server: .silent) { session in
        ScrollView {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 10, alignment: .top),
                    GridItem(.flexible(), spacing: 10, alignment: .top),
                    GridItem(.flexible(), spacing: 10, alignment: .top),
                ],
                alignment: .leading,
                spacing: 16
            ) {
                AlbumCard(
                    album: Samples.albums[0],
                    title: Samples.albums[0].title,
                    subtitle: Samples.albums[0].artistLine,
                    loader: session.artwork,
                    width: nil,
                    showsLibraryMark: true
                )
                AlbumCard(
                    album: Samples.albums[1],
                    title: Samples.albums[1].title,
                    subtitle: Samples.albums[1].artistLine,
                    loader: session.artwork,
                    width: nil,
                    showsLibraryMark: false
                )
                AlbumCard(
                    album: Samples.albumWithoutCover,
                    title: Samples.albumWithoutCover.title,
                    subtitle: Samples.albumWithoutCover.artistLine,
                    loader: session.artwork,
                    width: nil,
                    showsLibraryMark: true
                )
                ArtistCard(
                    artist: Samples.artists[0],
                    loader: session.artwork,
                    width: nil,
                    showsLibraryMark: true
                )
                ArtistCard(
                    artist: Samples.artists[1],
                    loader: session.artwork,
                    width: nil,
                    showsLibraryMark: false
                )
                PlaylistCard(playlist: Samples.playlist, loader: session.artwork, width: nil)
                PlaylistCard(playlist: Samples.generatedPlaylist, loader: session.artwork, width: nil)
                AlbumCard(
                    album: Samples.longAlbum,
                    title: Samples.longAlbum.title,
                    subtitle: Samples.longAlbum.artistLine,
                    loader: session.artwork,
                    width: nil,
                    showsLibraryMark: true
                )
            }
            .padding()
        }
    }
}

#Preview("Mosaics") {
    PreviewSession(
        chrome: .none,
        server: .answering { _ in SampleServer.notFoundAnswer }
    ) { session in
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                LazyVGrid(
                    columns: [
                        GridItem(.fixed(160), spacing: 16),
                        GridItem(.fixed(160), spacing: 16),
                    ],
                    alignment: .leading,
                    spacing: 16
                ) {
                    ForEach(0...4, id: \.self) { count in
                        MosaicView(
                            covers: Array(["al_1", "al_2", "al_3", "al_4"].prefix(count)),
                            loader: session.artwork,
                            pixelSize: 300,
                            side: 160
                        )
                    }
                }
                HStack(alignment: .top, spacing: 16) {
                    MosaicView(
                        covers: ["al_missing", "al_1", "al_2", "al_3", "al_4"],
                        loader: session.artwork,
                        pixelSize: 300,
                        side: 160
                    )
                    MosaicView(
                        covers: ["al_1", "al_2", "al_3", "al_4"],
                        loader: session.artwork,
                        pixelSize: 300,
                        side: 44
                    )
                }
            }
            .padding()
        }
    }
}

#Preview("Fetch Progress") {
    PreviewSession(chrome: .none, server: .silent) { _ in
        HStack(spacing: 16) {
            ForEach([0, 42, 78, 100], id: \.self) { percent in
                FetchProgressRing(percent: percent)
            }
        }
        .padding()
    }
}

#Preview("Buttons") {
    PreviewSession(chrome: .none, server: .silent) { _ in
        VStack(spacing: 24) {
            AccentButton(Text("Play")) {}
            AccentButton(Text("Play")) {}
                .disabled(true)
            GlassControlGroup {
                Button {} label: {
                    Image(systemName: "shuffle")
                        .frame(width: 44, height: 44)
                        .floatingControlGlass()
                }
                Button {} label: {
                    Image(systemName: "heart")
                        .frame(width: 44, height: 44)
                        .floatingControlGlass()
                }
            }
        }
        .padding()
    }
}

#Preview("Station Cards") {
    PreviewSession(server: .silent) { session in
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(Samples.stations) { station in
                    StationCard(session: session, station: station)
                }
            }
            .padding(.horizontal)
        }
    }
}

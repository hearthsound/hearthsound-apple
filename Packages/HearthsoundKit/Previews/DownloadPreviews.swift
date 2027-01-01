// SPDX-License-Identifier: MPL-2.0
// DownloadPreviews: song rows in every download state, at the default and the largest text size.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import SwiftUI
@testable import HSUI

/// A sample song for the download previews.
private func downloadSong(_ id: String, _ title: String) -> Song {
    Song(
        id: id,
        title: title,
        artists: [ArtistCredit(id: "ar_1", name: "Sample Artist")],
        albumID: "al_1",
        albumTitle: "Sample Album",
        duration: 200,
        availability: .local,
        inLibrary: true,
        hasImage: true
    )
}

/// The rows of the download preview, one per state.
private enum DownloadRows {
    static let done = downloadSong("tr_dl_done", "Downloaded Song")
    static let running = downloadSong("tr_dl_running", "Downloading Song")
    static let missing = downloadSong("tr_dl_missing", "Not on the Server")
    static let wifi = downloadSong("tr_dl_wifi", "Waiting for Wi-Fi")
    static let connection = downloadSong("tr_dl_connection", "Waiting for a Connection")

    static let all = [done, running, missing, wifi, connection]
}

/// The server of the download previews: every song is a stored 400-byte FLAC.
private let downloadServer = PreviewServer.answering { request in
    if request.path == "/rest/getSong" {
        let id = request.formValues.first { $0.name == "id" }?.value ?? ""
        return SampleServer.json("""
            {"subsonic-response":{"status":"ok","song":{"id":"\(id)","title":"Song",\
            "contentType":"audio/flac","suffix":"flac","size":400,"duration":180,\
            "hearthsound":{"availability":"local","inLibrary":true}}}}
            """)
    }
    return SampleServer.answer(request)
}

/// Sets up one download in every state on the session.
///
/// - Parameters:
///   - session: The preview session.
///   - transfers: Its fake transfers.
@MainActor
private func prepareDownloadRows(_ session: SessionModel, _ transfers: FakeTransfers) async {
    session.downloads.add(song: DownloadRows.done)
    session.downloads.add(song: DownloadRows.running)
    await SamplePlayback.waitUntil { transfers.starts.count >= 2 }

    if let job = transfers.starts.first(where: { $0.1.songID == DownloadRows.done.id })?.1 {
        try? FileManager.default.createDirectory(
            at: session.songFiles.downloadsDirectory,
            withIntermediateDirectories: true
        )
        try? Data(count: 400).write(
            to: session.songFiles.downloadsDirectory.appendingPathComponent(job.fileName)
        )
        transfers.running.removeAll { $0.songID == DownloadRows.done.id }
        transfers.emit(.finished(job, status: 200, byteCount: 400))
        await SamplePlayback.waitUntil { session.downloads.done.contains(DownloadRows.done.id) }
    }
    if let job = transfers.starts.first(where: { $0.1.songID == DownloadRows.running.id })?.1 {
        transfers.emit(.progress(job, received: 160, expected: 400))
        await SamplePlayback.waitUntil {
            session.downloads.items[DownloadRows.running.id]?.state == .downloading(fraction: 0.4)
        }
    }

    session.downloads.add(song: DownloadRows.missing)
    await SamplePlayback.waitUntil {
        transfers.starts.contains { $0.1.songID == DownloadRows.missing.id }
    }
    if let job = transfers.starts.first(where: { $0.1.songID == DownloadRows.missing.id })?.1 {
        transfers.running.removeAll { $0.songID == DownloadRows.missing.id }
        transfers.emit(.finished(job, status: 404, byteCount: 0))
        await SamplePlayback.waitUntil {
            session.downloads.items[DownloadRows.missing.id]?.state == .failed(.notOnServer)
        }
    }

    session.downloads.networkChanged(NetworkPath(isSatisfied: true, isExpensive: true))
    session.downloads.add(song: DownloadRows.wifi)
    await SamplePlayback.waitUntil {
        session.downloads.items[DownloadRows.wifi.id]?.state == .waiting(.wifi)
    }
    session.downloads.networkChanged(NetworkPath(isSatisfied: false, isExpensive: false))
    session.downloads.add(song: DownloadRows.connection)
    await SamplePlayback.waitUntil {
        session.downloads.items[DownloadRows.connection.id]?.state == .waiting(.connection)
    }
}

#Preview("Download Rows") {
    PreviewSession(server: downloadServer, prepareDownloads: { session, transfers in
        await prepareDownloadRows(session, transfers)
    }) { session in
        List {
            ForEach(DownloadRows.all, id: \.id) { song in
                SongRow(song: song, session: session, onPlay: {})
            }
        }
        .listStyle(.plain)
    }
}

#Preview("Download Rows Large Text") {
    PreviewSession(server: downloadServer, prepareDownloads: { session, transfers in
        await prepareDownloadRows(session, transfers)
    }) { session in
        List {
            ForEach(DownloadRows.all, id: \.id) { song in
                SongRow(song: song, session: session, onPlay: {})
            }
        }
        .listStyle(.plain)
        .dynamicTypeSize(.accessibility5)
    }
}

#Preview("Download Failure") {
    PreviewSession(server: downloadServer, prepareDownloads: { session, transfers in
        let song = downloadSong("tr_dl_refused", "Refused Download")
        session.downloads.add(song: song)
        await SamplePlayback.waitUntil { transfers.starts.contains { $0.1.songID == song.id } }
        if let job = transfers.starts.first(where: { $0.1.songID == song.id })?.1 {
            transfers.running.removeAll { $0.songID == song.id }
            transfers.emit(.finished(job, status: 403, byteCount: 0))
            await SamplePlayback.waitUntil {
                session.downloads.items[song.id]?.state == .failed(.serverError)
            }
        }
    }) { session in
        List {
            SongRow(song: downloadSong("tr_dl_refused", "Refused Download"), session: session, onPlay: {})
        }
        .listStyle(.plain)
    }
}

/// Stores one playlist and one album page for the downloaded screen previews.
///
/// - Parameters:
///   - library: The preview's library store.
///   - playlistName: The playlist's name.
///   - albumTitle: The album's title.
@MainActor
private func fillDownloadedLibrary(_ library: LibraryStore, playlistName: String, albumTitle: String) async {
    await library.replacePlaylists([
        Playlist(id: "pl_1", name: playlistName, songCount: 2, covers: ["al_1"]),
    ])
    await library.replacePage(
        AlbumDetail(
            id: "al_1",
            title: albumTitle,
            artistLine: "Sample Artist",
            artists: [ArtistCredit(id: "ar_1", name: "Sample Artist")]
        ),
        key: .album("al_1")
    )
}

/// Adds the playlist, liked and album sources of the downloaded previews and, when asked, finishes them.
///
/// - Parameters:
///   - session: The preview session.
///   - transfers: Its fake transfers.
///   - complete: Whether every transfer finishes.
@MainActor
private func addDownloadedSources(_ session: SessionModel, transfers: FakeTransfers, complete: Bool) async {
    let playlistSongs = [downloadSong("tr_dl_p1", "First Song"), downloadSong("tr_dl_p2", "Second Song")]
    let liked = [downloadSong("tr_dl_l1", "Liked Song")]
    let album = [downloadSong("tr_dl_a1", "Album Song")]
    session.downloads.add(.playlist("pl_1"), songs: playlistSongs)
    session.downloads.add(.liked, songs: liked)
    session.downloads.add(.album("al_1"), songs: album)
    await SamplePlayback.waitUntil { transfers.starts.count >= 4 }
    guard complete else { return }
    for (_, job) in transfers.starts {
        try? FileManager.default.createDirectory(
            at: session.songFiles.downloadsDirectory,
            withIntermediateDirectories: true
        )
        try? Data(count: 400).write(
            to: session.songFiles.downloadsDirectory.appendingPathComponent(job.fileName)
        )
        transfers.running.removeAll { $0.songID == job.songID }
        transfers.emit(.finished(job, status: 200, byteCount: 400))
    }
    await SamplePlayback.waitUntil { session.downloads.done.count == 4 }
}

#Preview("Downloaded Empty") {
    PreviewSession(server: downloadServer) { session in
        DownloadedScreen(session: session)
    }
}

#Preview("Downloaded Running") {
    PreviewSession(server: downloadServer, fill: { library in
        await fillDownloadedLibrary(library, playlistName: "Morning Mix", albumTitle: "Sample Album")
    }, prepareDownloads: { session, transfers in
        await addDownloadedSources(session, transfers: transfers, complete: false)
        if let job = transfers.starts.first?.1 {
            transfers.emit(.progress(job, received: 200, expected: 400))
        }
    }) { session in
        DownloadedScreen(session: session)
    }
}

#Preview("Downloaded Waiting for Wi-Fi") {
    PreviewSession(server: downloadServer, fill: { library in
        await fillDownloadedLibrary(library, playlistName: "Morning Mix", albumTitle: "Sample Album")
    }, prepareDownloads: { session, transfers in
        session.downloads.networkChanged(NetworkPath(isSatisfied: true, isExpensive: true))
        session.downloads.add(.playlist("pl_1"), songs: [downloadSong("tr_dl_p1", "First Song")])
        await SamplePlayback.waitUntil { session.downloads.items["tr_dl_p1"]?.state == .waiting(.wifi) }
    }) { session in
        DownloadedScreen(session: session)
    }
}

#Preview("Downloaded Failed") {
    PreviewSession(server: downloadServer, fill: { library in
        await fillDownloadedLibrary(library, playlistName: "Morning Mix", albumTitle: "Sample Album")
    }, prepareDownloads: { session, transfers in
        session.downloads.add(.playlist("pl_1"), songs: [
            downloadSong("tr_dl_p1", "First Song"),
            downloadSong("tr_dl_p2", "Second Song"),
        ])
        await SamplePlayback.waitUntil { transfers.starts.count >= 2 }
        if let job = transfers.starts.first(where: { $0.1.songID == "tr_dl_p1" })?.1 {
            transfers.running.removeAll { $0.songID == job.songID }
            transfers.emit(.finished(job, status: 404, byteCount: 0))
            await SamplePlayback.waitUntil {
                session.downloads.items["tr_dl_p1"]?.state == .failed(.notOnServer)
            }
        }
    }) { session in
        DownloadedScreen(session: session)
    }
}

#Preview("Downloaded Filled") {
    PreviewSession(server: downloadServer, fill: { library in
        await fillDownloadedLibrary(library, playlistName: "Morning Mix", albumTitle: "Sample Album")
    }, prepareDownloads: { session, transfers in
        await addDownloadedSources(session, transfers: transfers, complete: true)
    }) { session in
        DownloadedScreen(session: session)
    }
}

#Preview("Downloaded Long Titles") {
    PreviewSession(server: downloadServer, fill: { library in
        await fillDownloadedLibrary(
            library,
            playlistName: "A Very Long Playlist Name That Goes On for Quite a While Indeed",
            albumTitle: "An Album With an Extraordinarily Long Title That Keeps Going on and on"
        )
    }, prepareDownloads: { session, transfers in
        await addDownloadedSources(session, transfers: transfers, complete: true)
    }) { session in
        DownloadedScreen(session: session)
    }
}

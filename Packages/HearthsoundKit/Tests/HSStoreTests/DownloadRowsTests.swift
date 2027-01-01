// SPDX-License-Identifier: MPL-2.0
// DownloadRowsTests: the v6 migration, download sources and attempts in the library store.
import Foundation
import HSModel
import HSStore
import HSTransport
import SQLite3
import Testing

/// Creates a fresh temporary support directory for a test.
private func makeSupportDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("hs-download-rows-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A quiet log for tests.
private func quietLog() -> HSLog {
    HSLog { _, _ in }
}

/// Creates a song.
private func song(_ id: String, title: String? = nil) -> Song {
    Song(
        id: id,
        title: title ?? id,
        artists: [ArtistCredit(id: "ar_1", name: "Artist")],
        albumID: "al_1",
        albumTitle: "Album",
        duration: 180,
        availability: .local,
        inLibrary: true,
        isExplicit: false,
        hasImage: true
    )
}

/// A stored file as the server reports it.
private func storedFile(size: Int64 = 400) -> StoredFile {
    StoredFile(contentType: "audio/flac", suffix: "flac", size: size, duration: 180)
}

/// Runs one SQL statement against a database file.
private func sql(_ statement: String, at path: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
        throw NSError(domain: "sqlite", code: 1, userInfo: [NSLocalizedDescriptionKey: "open failed"])
    }
    defer { sqlite3_close(db) }
    sqlite3_busy_timeout(db, 5000)
    var error: UnsafeMutablePointer<CChar>?
    if sqlite3_exec(db, statement, nil, nil, &error) != SQLITE_OK {
        let message = error.map { String(cString: $0) } ?? "statement failed"
        sqlite3_free(error)
        throw NSError(domain: "sqlite", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// Reads one integer from a database file.
private func count(_ query: String, at path: String) throws -> Int {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
        throw NSError(domain: "sqlite", code: 1, userInfo: [NSLocalizedDescriptionKey: "open failed"])
    }
    defer { sqlite3_close(db) }
    sqlite3_busy_timeout(db, 5000)
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
        throw NSError(domain: "sqlite", code: 3, userInfo: [NSLocalizedDescriptionKey: "query failed"])
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
    return Int(sqlite3_column_int64(statement, 0))
}

/// Collects the values a stream yields.
private final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    private var task: Task<Void, Never>?

    /// Starts consuming the stream.
    init(_ stream: AsyncStream<Value>) {
        task = Task { [weak self] in
            for await value in stream {
                guard let self else { return }
                self.lock.withLock { self.values.append(value) }
            }
        }
    }

    /// The values received so far.
    var all: [Value] {
        lock.withLock { values }
    }

    /// Stops consuming.
    func cancel() {
        task?.cancel()
    }
}

/// Polls a condition with a real-time timeout.
private func poll(timeout: TimeInterval = 20, until condition: @escaping () -> Bool) async {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(timeout))
    while clock.now < deadline {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite("Download rows")
struct DownloadRowsTests {
    /// Checks that a v5 database gains the download columns and tables, that
    /// existing kept rows are not downloads, and that the new tables work.
    @Test func migrationToV6() async throws {
        let directory = try makeSupportDirectory()
        let account = directory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent("acct-1", isDirectory: true)
        let old = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        await old.saveKeptSong(KeptSongRow(
            songID: "tr_old",
            fileName: "old.flac",
            byteCount: 400,
            isTranscode: false,
            file: storedFile(),
            lastPlayedAt: 1
        ))
        let file = account.appendingPathComponent("library.sqlite")
        try sql("""
            DELETE FROM keptSong;
            DROP TABLE downloadAttempt;
            DROP TABLE downloadSourceSong;
            DROP TABLE downloadSource;
            ALTER TABLE keptSong DROP COLUMN isDownload;
            ALTER TABLE keptSong DROP COLUMN isOutdated;
            DELETE FROM grdb_migrations WHERE identifier = 'v6';
            """, at: file.path)
        try sql("""
            INSERT INTO keptSong (songID, fileName, byteCount, isTranscode, file, lastPlayedAt)
            VALUES ('tr_old', 'old.flac', 400, 0, '{"contentType":"audio/flac","suffix":"flac","size":400,"duration":180}', 1);
            """, at: file.path)

        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer {
            old.erase()
            store.erase()
        }
        let row = try #require(store.keptSong(songID: "tr_old"))
        #expect(!row.isDownload)
        #expect(!row.isOutdated)

        try await store.saveDownloadSource(key: "album:al_1", songs: [song("tr_1")])
        #expect(try store.downloadSources().map(\.key) == ["album:al_1"])
    }

    /// Checks sources store their song ids in order, replace and remove them.
    @Test func sourceRoundTrip() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        try await store.saveDownloadSource(key: "liked", songs: [song("tr_1"), song("tr_2")])
        try await store.saveDownloadSource(key: "playlist:pl_1", songs: [song("tr_3")])
        var sources = try store.downloadSources()
        #expect(sources.map(\.key) == ["liked", "playlist:pl_1"])
        #expect(sources[0].songIDs == ["tr_1", "tr_2"])
        #expect(sources[0].checkedAt != nil)
        #expect(sources[1].source == .playlist("pl_1"))

        try await store.setDownloadSongs(key: "playlist:pl_1", songIDs: ["tr_3", "tr_1"], checkedAt: 42)
        sources = try store.downloadSources()
        #expect(sources[1].songIDs == ["tr_3", "tr_1"])
        #expect(sources[1].checkedAt == 42)

        try await store.removeDownloadSource(key: "liked")
        #expect(try store.downloadSources().map(\.key) == ["playlist:pl_1"])
        #expect(try await store.setDownloadSongs(key: "liked", songIDs: ["tr_9"], checkedAt: 7) == false)
        #expect(try store.downloadSources().map(\.key) == ["playlist:pl_1"])
    }

    /// Checks that clearing a song list and pruning old pages keep the songs
    /// and album page of a download source.
    @Test func trimmingSparesSources() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }
        let file = directory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent("acct-1", isDirectory: true)
            .appendingPathComponent("library.sqlite")

        await store.replaceSongs([song("tr_1")], in: .album("al_source"), revision: nil)
        try await store.saveDownloadSource(key: "album:al_source", songs: [song("tr_1")])
        await store.replaceSongs([], in: .album("al_source"), revision: nil)
        #expect(try count("SELECT COUNT(*) FROM song WHERE id = 'tr_1'", at: file.path) == 1)

        await store.replacePage(AlbumDetail(id: "al_source", title: "Kept"), key: .album("al_source"))
        for index in 1...205 {
            let id = String(format: "al_%03d", index)
            await store.replacePage(AlbumDetail(id: id, title: "Album \(index)"), key: .album(id))
        }
        let kept = Recorder(store.page(AlbumDetail.self, key: .album("al_source")))
        defer { kept.cancel() }
        await poll { (kept.all.last ?? nil) != nil }
        let page = try #require(kept.all.last ?? nil)
        #expect(page.title == "Kept")
        // Other newest pages beyond the 200 limit were pruned.
        #expect(try count("SELECT COUNT(*) FROM page WHERE key LIKE 'album:%'", at: file.path) == 201)
    }

    /// Checks an attempt becomes a download row, and the replaced row's name
    /// and kind are returned.
    @Test func attemptFinishesIntoDownload() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        let first = DownloadAttempt(
            songID: "tr_1",
            fileName: "tr_1-400.flac",
            file: storedFile(),
            isTranscode: false
        )
        try await store.saveAttempt(first)
        #expect(try store.attempts().count == 1)
        #expect(try await store.finishAttempt(songID: "tr_1", byteCount: 380) == nil)
        #expect(try store.attempts().isEmpty)
        let row = try #require(try store.downloads().first)
        #expect(row.songID == "tr_1")
        #expect(row.fileName == "tr_1-400.flac")
        #expect(row.byteCount == 380)
        #expect(row.isDownload)
        #expect(!row.isOutdated)
        #expect(try store.downloadBytes() == 380)

        // A kept copy is replaced by a download and reported as not a download.
        await store.saveKeptSong(KeptSongRow(
            songID: "tr_2",
            fileName: "kept.flac",
            byteCount: 100,
            isTranscode: false,
            file: storedFile(),
            lastPlayedAt: 1
        ))
        let second = DownloadAttempt(
            songID: "tr_2",
            fileName: "tr_2-400.t.opus",
            file: storedFile(),
            isTranscode: true,
            attempts: 2,
            failure: .serverError
        )
        try await store.saveAttempt(second)
        let failed = try #require(try store.attempts().first)
        #expect(failed.attempts == 2)
        #expect(failed.failure == .serverError)
        let replaced = try #require(try await store.finishAttempt(songID: "tr_2", byteCount: 900))
        #expect(replaced == ReplacedKeptFile(fileName: "kept.flac", wasDownload: false))
        #expect(try store.downloadBytes() == 380 + 900)
        // An outdated download is reported as a download when replaced.
        var row2 = try #require(try store.downloads().first { $0.songID == "tr_2" })
        row2 = KeptSongRow(
            songID: row2.songID,
            fileName: row2.fileName,
            byteCount: row2.byteCount,
            isTranscode: row2.isTranscode,
            file: row2.file,
            lastPlayedAt: row2.lastPlayedAt,
            isDownload: true,
            isOutdated: true
        )
        await store.saveKeptSong(row2)
        try await store.saveAttempt(second)
        let again = try #require(try await store.finishAttempt(songID: "tr_2", byteCount: 900))
        #expect(again == ReplacedKeptFile(fileName: "tr_2-400.t.opus", wasDownload: true))
    }

    /// Checks the snapshot observation reports sources, done ids and attempts,
    /// and that the phone id stream includes both kinds.
    @Test func observations() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        let states = Recorder(store.downloadState())
        defer { states.cancel() }
        let onPhone = Recorder(store.songIDsOnPhone())
        defer { onPhone.cancel() }

        try await store.saveDownloadSource(key: "liked", songs: [song("tr_1")])
        try await store.saveAttempt(DownloadAttempt(
            songID: "tr_1",
            fileName: "tr_1-400.flac",
            file: storedFile(),
            isTranscode: false
        ))
        try await store.saveAttempt(DownloadAttempt(
            songID: "tr_2",
            fileName: "tr_2-400.flac",
            file: storedFile(),
            isTranscode: false,
            failure: .fetchFailed("no-candidates")
        ))
        await store.saveKeptSong(KeptSongRow(
            songID: "tr_kept",
            fileName: "kept.flac",
            byteCount: 10,
            isTranscode: false,
            file: storedFile(),
            lastPlayedAt: 1
        ))
        await poll {
            let latest = states.all.last
            return latest?.sources.first?.songIDs == ["tr_1"] && latest?.attempts.count == 2
        }
        let snapshot = try #require(states.all.last)
        #expect(snapshot.done.isEmpty)
        #expect(snapshot.attempts.first(where: { $0.songID == "tr_2" })?.failure == .fetchFailed("no-candidates"))

        await poll { onPhone.all.last == ["tr_kept"] }
        _ = try await store.finishAttempt(songID: "tr_1", byteCount: 400)
        await poll {
            states.all.last?.done == ["tr_1"] && onPhone.all.last == ["tr_1", "tr_kept"]
        }
        #expect(try store.downloads().map(\.songID) == ["tr_1"])
    }

    /// Checks a closed store throws instead of reporting nothing wanted.
    @Test func closedStoreThrows() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        store.erase()
        #expect(throws: HSError.cancelled) { try store.downloadSources() }
        await #expect(throws: HSError.cancelled) { try await store.saveDownloadSource(key: "liked", songs: []) }
    }
    /// Checks the downloaded collection lists every wanted song once, by title, indexed by letter.
    @Test func downloadedCollectionIsUniqueAndOrdered() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        try await store.saveDownloadSource(key: "album:al_1", songs: [song("tr_2", title: "Beta"), song("tr_1", title: "alpha")])
        try await store.saveDownloadSource(key: "liked", songs: [song("tr_1", title: "alpha"), song("tr_3", title: "Gamma")])

        #expect(store.songs(in: .downloaded)?.map(\.id) == ["tr_1", "tr_2", "tr_3"])
        let list = Recorder(store.songList(in: .downloaded))
        defer { list.cancel() }
        await poll { (list.all.last ?? nil)?.songs.count == 3 }
        let stored = try #require(list.all.last ?? nil)
        #expect(stored.sections.map(\.id) == ["A", "B", "G"])
        #expect(stored.songs.map(\.id) == ["tr_1", "tr_2", "tr_3"])

        try await store.removeDownloadSource(key: "liked")
        #expect(store.songs(in: .downloaded)?.map(\.id) == ["tr_1", "tr_2"])
    }

}

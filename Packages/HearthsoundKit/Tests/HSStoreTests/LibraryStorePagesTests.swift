// SPDX-License-Identifier: MPL-2.0
// LibraryStorePagesTests: the v2 migration, page storage and pruning, optimistic
// entity changes and keeping song details on queue writes.
import Foundation
import HSModel
import HSStore
import HSTransport
import SQLite3
import Testing

/// Creates a fresh temporary support directory for a test.
private func makeSupportDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("hs-library-pages-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A quiet log for tests.
private func quietLog() -> HSLog {
    HSLog { _, _ in }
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

/// Runs one SQL statement against a database file, creating it when needed.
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

/// A song with feedback and library flags.
private func song(
    _ id: String,
    isLiked: Bool = false,
    isDisliked: Bool = false,
    rating: Int = 0,
    inLibrary: Bool = true,
    isExplicit: Bool = false
) -> Song {
    Song(
        id: id,
        title: id,
        artists: [ArtistCredit(id: "ar_1", name: "Artist")],
        albumID: "al_1",
        availability: .local,
        inLibrary: inLibrary,
        isExplicit: isExplicit,
        hasImage: true,
        feedback: Feedback(isLiked: isLiked, isDisliked: isDisliked, rating: rating)
    )
}

/// The v1 schema the store shipped with.
private let v1Schema = """
    CREATE TABLE song (
        id TEXT PRIMARY KEY NOT NULL,
        title TEXT NOT NULL,
        artists TEXT NOT NULL,
        albumID TEXT,
        albumTitle TEXT,
        duration DOUBLE,
        availability TEXT NOT NULL,
        inLibrary INTEGER NOT NULL,
        isExplicit INTEGER NOT NULL,
        hasImage INTEGER NOT NULL
    );
    CREATE TABLE collection (
        key TEXT PRIMARY KEY NOT NULL,
        revision TEXT
    );
    CREATE TABLE collectionSong (
        collectionKey TEXT NOT NULL REFERENCES collection(key) ON DELETE CASCADE,
        position INTEGER NOT NULL,
        songID TEXT NOT NULL REFERENCES song(id) ON DELETE CASCADE,
        PRIMARY KEY (collectionKey, position)
    );
    CREATE INDEX collectionSong_song ON collectionSong(songID);
    CREATE TABLE playlist (
        id TEXT PRIMARY KEY NOT NULL,
        position INTEGER NOT NULL,
        name TEXT NOT NULL,
        songCount INTEGER NOT NULL,
        duration DOUBLE NOT NULL,
        changed TEXT NOT NULL
    );
    CREATE TABLE album (
        id TEXT PRIMARY KEY NOT NULL,
        position INTEGER NOT NULL,
        title TEXT NOT NULL,
        artistLine TEXT NOT NULL,
        edition TEXT,
        year INTEGER,
        sortName TEXT
    );
    CREATE TABLE albumArtist (
        albumID TEXT NOT NULL REFERENCES album(id) ON DELETE CASCADE,
        artistID TEXT NOT NULL,
        position INTEGER NOT NULL,
        PRIMARY KEY (albumID, artistID)
    );
    CREATE INDEX albumArtist_artist ON albumArtist(artistID);
    CREATE TABLE artist (
        id TEXT PRIMARY KEY NOT NULL,
        position INTEGER NOT NULL,
        name TEXT NOT NULL,
        indexTitle TEXT NOT NULL
    );
    CREATE TABLE recentItem (
        position INTEGER PRIMARY KEY NOT NULL,
        kind TEXT NOT NULL,
        itemID TEXT NOT NULL,
        title TEXT NOT NULL,
        subtitle TEXT NOT NULL,
        playedAt INTEGER NOT NULL
    );
    CREATE TABLE pendingPlay (
        id TEXT PRIMARY KEY NOT NULL,
        songID TEXT NOT NULL,
        startedAt INTEGER NOT NULL,
        attempts INTEGER NOT NULL
    );
    CREATE TABLE setting (
        key TEXT PRIMARY KEY NOT NULL,
        value TEXT NOT NULL
    );
    CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
    INSERT INTO grdb_migrations (identifier) VALUES ('v1');
    INSERT INTO collection (key, revision) VALUES ('playlists', NULL);
    INSERT INTO playlist (id, position, name, songCount, duration, changed)
        VALUES ('pl_old', 0, 'Old Mix', 2, 120, 'c1');
    INSERT INTO pendingPlay (id, songID, startedAt, attempts)
        VALUES ('play-1', 'tr_1', 1700000000000, 0);
    """

@Suite("LibraryStore pages")
struct LibraryStorePagesTests {
    /// Checks that a v1 database migrates to v2 and keeps its pending play and
    /// playlist.
    @Test func migrationFromV1KeepsData() async throws {
        let directory = try makeSupportDirectory()
        let accountDirectory = directory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent("acct-old", isDirectory: true)
        try FileManager.default.createDirectory(at: accountDirectory, withIntermediateDirectories: true)
        let file = accountDirectory.appendingPathComponent("library.sqlite")
        try sql(v1Schema, at: file.path)

        let store = LibraryStore(accountID: "acct-old", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        let plays = store.pendingPlays()
        #expect(plays.count == 1)
        #expect(plays.first?.songID == "tr_1")
        let recorder = Recorder(store.playlists())
        defer { recorder.cancel() }
        await poll {
            if let latest = recorder.all.last ?? nil {
                return latest.map(\.id) == ["pl_old"]
            }
            return false
        }
        let playlist = try #require(recorder.all.last ?? nil).first
        #expect(playlist?.name == "Old Mix")
        #expect(playlist?.covers == [])
        #expect(playlist?.generatedBy == nil)

        // The v2 columns work on the migrated database.
        let stored = song("tr_1", isLiked: true, rating: 4)
        await store.replaceSongs([stored], in: .liked, revision: nil)
        #expect(store.songs(in: .liked)?.first?.feedback == stored.feedback)
    }

    /// Checks that the v4 migration takes the opinions and library memberships
    /// from the lists and pages an older version stored.
    @Test func migrationToV4KnowsStoredOpinions() async throws {
        let directory = try makeSupportDirectory()
        do {
            let old = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
            await old.replaceAlbums([Album(id: "al_listed", title: "Listed")])
            await old.replaceArtists([Artist(id: "ar_listed", name: "Listed")])
            let opinion = Feedback(isLiked: true, rating: 4)
            await old.replacePage(
                AlbumDetail(id: "al_paged", title: "Paged", inLibrary: false, feedback: opinion),
                key: .album("al_paged")
            )
        }
        let file = directory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent("acct-1", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        try sql(
            "DROP TABLE entityStatus; DELETE FROM grdb_migrations WHERE identifier = 'v4';",
            at: file.path
        )

        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }
        var iterator = store.entityStatuses().makeAsyncIterator()
        let statuses = await iterator.next() ?? [:]
        #expect(statuses["al_listed"] == EntityStatus(inLibrary: true))
        #expect(statuses["ar_listed"] == EntityStatus(inLibrary: true))
        #expect(
            statuses["al_paged"]
                == EntityStatus(feedback: Feedback(isLiked: true, rating: 4), inLibrary: false)
        )
    }

    /// Checks that the v5 migration adds playlist ownership with safe defaults,
    /// and that the columns round-trip afterwards.
    @Test func migrationToV5AddsPlaylistColumns() async throws {
        let directory = try makeSupportDirectory()
        do {
            let old = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
            await old.replacePlaylists([
                Playlist(id: "pl_1", name: "Mix", owner: "admin", isPublic: true, isTemporary: true),
            ])
        }
        let file = directory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent("acct-1", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        try sql(
            "ALTER TABLE playlist DROP COLUMN owner; ALTER TABLE playlist DROP COLUMN isPublic; ALTER TABLE playlist DROP COLUMN isTemporary; DELETE FROM grdb_migrations WHERE identifier = 'v5';",
            at: file.path
        )

        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }
        let migrated = try #require(store.storedPlaylists()?.first)
        #expect(migrated.owner == "")
        #expect(migrated.isPublic == false)
        #expect(migrated.isTemporary == false)

        let updated = Playlist(
            id: "pl_1",
            name: "Mix",
            owner: "sam",
            isPublic: true,
            isTemporary: true
        )
        await store.replacePlaylists([updated])
        #expect(store.storedPlaylists()?.first == updated)
    }

    /// Checks a page round trip, and that JSON that no longer decodes reads as
    /// nothing stored.
    @Test func pageRoundTripAndUndecodableJSON() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        let detail = AlbumDetail(
            id: "al_1",
            title: "Record",
            edition: "Deluxe",
            artistLine: "Band",
            artists: [ArtistCredit(id: "ar_1", name: "Band")],
            releaseDate: "2001",
            year: 2001,
            albumType: "album",
            trackCount: 3,
            duration: 600,
            inLibrary: true,
            feedback: Feedback(isLiked: true, isDisliked: false, rating: 4),
            moreByArtist: [Album(id: "al_2", title: "Next")],
            isComplete: false
        )
        await store.replacePage(detail, key: .album("al_1"))

        let recorder = Recorder(store.page(AlbumDetail.self, key: .album("al_1")))
        defer { recorder.cancel() }
        await poll { recorder.all.last == .some(detail) }
        #expect(recorder.all.last == .some(detail))

        // Break the stored JSON from a second connection. An open stream does not notice that, so a new one reads it.
        let file = directory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent("acct-1", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        try sql("UPDATE page SET value = 'not json' WHERE key = 'album:al_1';", at: file.path)
        let reader = Recorder(store.page(AlbumDetail.self, key: .album("al_1")))
        defer { reader.cancel() }
        await poll { !reader.all.isEmpty }
        #expect(reader.all == [nil])

        // Every page key shape is distinct and stable.
        #expect(PageKey.album("al_1").rawValue == "album:al_1")
        #expect(PageKey.artist("ar_1").rawValue == "artist:ar_1")
        #expect(PageKey.albums(.sorted(.name)).rawValue == "albums:name")
        #expect(PageKey.albums(.genre("hip hop")).rawValue == "albums:genre:hip hop")
        #expect(PageKey.artists(.played).rawValue == "artists:played")
        #expect(PageKey.home(.likedAlbums).rawValue == "home:liked-albums")
        #expect(PageKey.homeList(.recentlyAdded).rawValue == "home-list:recently-added")
        #expect(PageKey.genres.rawValue == "genres")
    }

    /// Checks that writing an entity page keeps the 200 newest pages and drops
    /// the song lists of the removed ones.
    @Test func entityPagesArePrunedAt200() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        // The first album page owns an album song list.
        let firstID = "al_000"
        await store.replacePage(AlbumDetail(id: firstID, title: "First"), key: .album(firstID))
        await store.replaceSongs([song("tr_first")], in: .album(firstID), revision: nil)
        #expect(store.songs(in: .album(firstID))?.count == 1)

        for index in 1...200 {
            let id = String(format: "al_%03d", index)
            await store.replacePage(AlbumDetail(id: id, title: "Album \(index)"), key: .album(id))
        }

        // 200 pages remain, so the first page and its collection are gone.
        #expect(store.songs(in: .album(firstID)) == nil)
        let gone = Recorder(store.page(AlbumDetail.self, key: .album(firstID)))
        defer { gone.cancel() }
        await poll { gone.all.last == .some(nil) }
        let keptID = "al_200"
        let kept = Recorder(store.page(AlbumDetail.self, key: .album(keptID)))
        defer { kept.cancel() }
        await poll {
            if let page = kept.all.last ?? nil {
                return page.id == keptID
            }
            return false
        }

        // Artist pages drop their top and preview song lists the same way.
        let artistID = "ar_000"
        await store.replacePage(ArtistDetail(id: artistID, name: "First"), key: .artist(artistID))
        await store.replaceSongs([song("tr_top")], in: .artistTop(artistID), revision: nil)
        await store.replaceSongs([song("tr_preview")], in: .artistPreview(artistID), revision: nil)
        for index in 1...201 {
            let id = String(format: "ar_%03d", index)
            await store.replacePage(ArtistDetail(id: id, name: "Artist \(index)"), key: .artist(id))
        }
        #expect(store.songs(in: .artistTop(artistID)) == nil)
        #expect(store.songs(in: .artistPreview(artistID)) == nil)
    }

    /// Checks optimistic changes reach songs, album pages and artist pages.
    @Test func applyingOptimisticChanges() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        let original = song("tr_1", inLibrary: true)
        await store.replaceSongs([original], in: .liked, revision: nil)
        let liked = Feedback(isLiked: true, isDisliked: false, rating: 5)
        await store.apply(EntityChange(id: "tr_1", feedback: liked, inLibrary: false))
        let updated = try #require(store.songs(in: .liked)?.first)
        #expect(updated.feedback == liked)
        #expect(!updated.inLibrary)

        // A feedback-only change leaves library membership as stored.
        let disliking = Feedback(isLiked: false, isDisliked: true, rating: 5)
        await store.apply(EntityChange(id: "tr_1", feedback: disliking))
        let second = try #require(store.songs(in: .liked)?.first)
        #expect(second.feedback == disliking)
        #expect(!second.inLibrary)

        let albumDetail = AlbumDetail(
            id: "al_1",
            title: "Record",
            inLibrary: true,
            feedback: Feedback()
        )
        await store.replacePage(albumDetail, key: .album("al_1"))
        await store.apply(EntityChange(id: "al_1", feedback: liked, inLibrary: false))
        let albumRecorder = Recorder(store.page(AlbumDetail.self, key: .album("al_1")))
        defer { albumRecorder.cancel() }
        await poll {
            if let page = albumRecorder.all.last ?? nil {
                return page.feedback == liked
            }
            return false
        }
        let storedAlbum = try #require(albumRecorder.all.last ?? nil)
        #expect(!storedAlbum.inLibrary)

        let artistDetail = ArtistDetail(id: "ar_1", name: "Band", inLibrary: true)
        await store.replacePage(artistDetail, key: .artist("ar_1"))
        await store.apply(EntityChange(id: "ar_1", feedback: Feedback(isLiked: false, isDisliked: true, rating: 2)))
        let artistRecorder = Recorder(store.page(ArtistDetail.self, key: .artist("ar_1")))
        defer { artistRecorder.cancel() }
        await poll {
            if let page = artistRecorder.all.last ?? nil {
                return page.feedback == Feedback(isLiked: false, isDisliked: true, rating: 2)
            }
            return false
        }

        // An unknown id changes nothing.
        await store.apply(EntityChange(id: "al_missing", feedback: liked))
        #expect(store.songs(in: .liked)?.first?.feedback == disliking)
    }

    /// Checks that album and artist statuses take changes without a stored
    /// page, leave the library when their list drops them, and lose likes the
    /// server no longer reports.
    @Test func statusesFollowListsAndChanges() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        let recorder = Recorder(store.entityStatuses())
        defer { recorder.cancel() }

        await store.saveStatuses([
            "al_1": EntityStatus(
                feedback: Feedback(isLiked: true, rating: 4),
                inLibrary: true
            ),
        ])
        await poll { recorder.all.last?["al_1"]?.feedback == Feedback(isLiked: true, rating: 4) }
        #expect(recorder.all.last?["al_1"]?.inLibrary == true)

        // A rating reaches the status even though no album page is stored.
        await store.apply(EntityChange(id: "al_1", feedback: Feedback(isLiked: true, rating: 5)))
        await poll { recorder.all.last?["al_1"]?.feedback == Feedback(isLiked: true, rating: 5) }
        #expect(recorder.all.last?["al_1"]?.inLibrary == true)

        // The album list no longer holds the album, which keeps its rating.
        await store.replaceAlbums([])
        await poll { recorder.all.last?["al_1"]?.inLibrary == false }
        #expect(recorder.all.last?["al_1"]?.feedback == Feedback(isLiked: true, rating: 5))

        // The liked lists no longer hold it, so the like goes and the rating stays.
        await store.clearLikes(except: [])
        await poll { recorder.all.last?["al_1"]?.feedback == Feedback(rating: 5) }
        #expect(recorder.all.last?["al_1"]?.inLibrary == false)
    }

    /// Checks `keepsDetails` keeps the stored explicit and library flags while
    /// still storing the feedback a queue answer carries.
    @Test func keepsDetailsOnQueueWrites() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        let detailed = song("tr_1", isLiked: false, rating: 0, inLibrary: false, isExplicit: true)
        await store.replaceSongs([detailed], in: .liked, revision: nil, keepsDetails: false)

        // Queue items default to inLibrary true and isExplicit false.
        let queueSong = song("tr_1", isLiked: true, rating: 3, inLibrary: true, isExplicit: false)
        await store.replaceSongs([queueSong], in: .liked, revision: nil, keepsDetails: true)
        let kept = try #require(store.songs(in: .liked)?.first)
        #expect(kept.isExplicit == true)
        #expect(kept.inLibrary == true)
        #expect(kept.feedback == Feedback(isLiked: true, isDisliked: false, rating: 3))

        await store.replaceSongs([queueSong], in: .liked, revision: nil, keepsDetails: false)
        let replaced = try #require(store.songs(in: .liked)?.first)
        #expect(replaced.isExplicit == false)
        #expect(replaced.inLibrary == true)
    }

    /// Checks the song list read groups the title order into sections and
    /// leaves every other order unsectioned.
    @Test func songListGroupsOnlyTitleOrder() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        let songs = [
            Song(id: "tr_1", title: "Alpha", availability: .local),
            Song(id: "tr_2", title: "Beta", availability: .local),
        ]
        await store.replaceSongs(songs, in: .library(.sorted(.title)), revision: nil)
        let recorder = Recorder(store.songList(in: .library(.sorted(.title))))
        defer { recorder.cancel() }
        await poll { (recorder.all.last ?? nil) != nil }
        let list = try #require(recorder.all.last ?? nil)
        #expect(list.sections.map(\.id) == ["A", "B"])
        #expect(list.songs.map(\.id) == ["tr_1", "tr_2"])

        await store.replaceSongs(songs, in: .library(.sorted(.artist)), revision: nil)
        let plain = Recorder(store.songList(in: .library(.sorted(.artist))))
        defer { plain.cancel() }
        await poll { (plain.all.last ?? nil) != nil }
        let other = try #require(plain.all.last ?? nil)
        #expect(other.sections.map(\.id) == [""])
        #expect(other.sections[0].entries.count == 2)

        // A descending title list keeps the first letter and puts the rest in
        // the trailing section, so no section index ever jumps backwards.
        let descending = [songs[1], songs[0]]
        await store.replaceSongs(descending, in: .library(.sorted(.title)), revision: "rev-1")
        let down = Recorder(store.songList(in: .library(.sorted(.title))))
        defer { down.cancel() }
        await poll {
            if let latest = down.all.last ?? nil {
                return latest.sections.map(\.id) == ["B", "#end"]
            }
            return false
        }
    }
}

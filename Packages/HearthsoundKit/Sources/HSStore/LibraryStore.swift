// SPDX-License-Identifier: MPL-2.0
// LibraryStore: the per-account SQLite library database, its schema and observations.
import Foundation
import GRDB
import HSModel
import HSTransport

/// The per-account local library: playlists, albums, artists, recent items,
/// song lists, player settings and counted plays waiting to be sent.
///
/// The database lives at `<supportDirectory>/accounts/<accountID>/library.sqlite`,
/// excluded from backup and readable while the phone is locked. A damaged file
/// is replaced by a fresh one; when even that fails the store keeps an
/// in-memory database instead.
package final class LibraryStore: Sendable {
    /// The database file's name inside the account folder.
    private static let fileName = "library.sqlite"
    /// The setting key holding the player's shuffle and repeat choices.
    private static let playerSettingsKey = "player"

    private let accountDirectory: URL
    private let log: HSLog
    private let writer: any DatabaseWriter
    private let pool: DatabasePool?
    private let queue: DatabaseQueue?
    private let lifecycle = Lifecycle()

    /// The collection keys whose presence marks a list as read at least once.
    private enum ListKey {
        static let playlists = "playlists"
        static let albums = "albums"
        static let artists = "artists"
        static let recent = "recent"
        static let playlistPrefix = "playlist:"
    }

    /// Creates or opens the library database for one account.
    ///
    /// - Parameters:
    ///   - accountID: The account whose library this is.
    ///   - supportDirectory: The support directory holding `accounts.json`.
    ///   - log: The log for read and write failures.
    package init(accountID: String, supportDirectory: URL, log: HSLog = .live) {
        let directory = supportDirectory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(accountID, isDirectory: true)
        self.accountDirectory = directory
        self.log = log
        let opened = Self.open(directory: directory, log: log)
        self.writer = opened.writer
        self.pool = opened.pool
        self.queue = opened.queue
    }

    // MARK: - List writes

    /// Replaces the stored playlist list and drops song lists of removed playlists.
    ///
    /// - Parameter playlists: The playlist list, in display order.
    package func replacePlaylists(_ playlists: [Playlist]) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(sql: "DELETE FROM playlist")
                for (position, playlist) in playlists.enumerated() {
                    try db.execute(
                        sql: """
                            INSERT INTO playlist (id, position, name, songCount, duration, changed)
                            VALUES (:id, :position, :name, :songCount, :duration, :changed)
                            """,
                        arguments: [
                            "id": playlist.id,
                            "position": position,
                            "name": playlist.name,
                            "songCount": playlist.songCount,
                            "duration": playlist.duration,
                            "changed": playlist.changed,
                        ]
                    )
                }
                let live = Set(playlists.map { ListKey.playlistPrefix + $0.id })
                let stored = try String.fetchAll(
                    db,
                    sql: "SELECT key FROM collection WHERE key LIKE ?",
                    arguments: [ListKey.playlistPrefix + "%"]
                )
                for key in stored where !live.contains(key) {
                    try db.execute(sql: "DELETE FROM collection WHERE key = ?", arguments: [key])
                }
                try Self.markRead(db, key: ListKey.playlists, revision: nil)
                try Self.deleteOrphanSongs(db)
            }
        } catch {
            log.error("Library playlists could not be stored")
        }
    }

    /// Replaces the stored album list.
    ///
    /// - Parameter albums: The albums, in display order.
    package func replaceAlbums(_ albums: [Album]) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(sql: "DELETE FROM album")
                for (position, album) in albums.enumerated() {
                    try db.execute(
                        sql: """
                            INSERT INTO album (id, position, title, artistLine, edition, year, sortName)
                            VALUES (:id, :position, :title, :artistLine, :edition, :year, :sortName)
                            """,
                        arguments: [
                            "id": album.id,
                            "position": position,
                            "title": album.title,
                            "artistLine": album.artistLine,
                            "edition": album.edition,
                            "year": album.year,
                            "sortName": album.sortName,
                        ]
                    )
                    for (artistPosition, artistID) in album.artistIDs.enumerated() {
                        try db.execute(
                            sql: """
                                INSERT OR REPLACE INTO albumArtist (albumID, artistID, position)
                                VALUES (:albumID, :artistID, :position)
                                """,
                            arguments: [
                                "albumID": album.id,
                                "artistID": artistID,
                                "position": artistPosition,
                            ]
                        )
                    }
                }
                try Self.markRead(db, key: ListKey.albums, revision: nil)
            }
        } catch {
            log.error("Library albums could not be stored")
        }
    }

    /// Replaces the stored artist list.
    ///
    /// - Parameter artists: The artists, in display order.
    package func replaceArtists(_ artists: [Artist]) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(sql: "DELETE FROM artist")
                for (position, artist) in artists.enumerated() {
                    try db.execute(
                        sql: """
                            INSERT INTO artist (id, position, name, indexTitle)
                            VALUES (:id, :position, :name, :indexTitle)
                            """,
                        arguments: [
                            "id": artist.id,
                            "position": position,
                            "name": artist.name,
                            "indexTitle": artist.indexTitle,
                        ]
                    )
                }
                try Self.markRead(db, key: ListKey.artists, revision: nil)
            }
        } catch {
            log.error("Library artists could not be stored")
        }
    }

    /// Replaces the stored recently played list.
    ///
    /// - Parameter items: The recent items, newest first.
    package func replaceRecent(_ items: [RecentItem]) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(sql: "DELETE FROM recentItem")
                for (position, item) in items.enumerated() {
                    try db.execute(
                        sql: """
                            INSERT INTO recentItem (position, kind, itemID, title, subtitle, playedAt)
                            VALUES (:position, :kind, :itemID, :title, :subtitle, :playedAt)
                            """,
                        arguments: [
                            "position": position,
                            "kind": item.kind.rawValue,
                            "itemID": item.itemID,
                            "title": item.title,
                            "subtitle": item.subtitle,
                            "playedAt": Self.milliseconds(item.playedAt),
                        ]
                    )
                }
                try Self.markRead(db, key: ListKey.recent, revision: nil)
            }
        } catch {
            log.error("Library recent items could not be stored")
        }
    }

    /// Replaces one song list and the songs it refers to.
    ///
    /// Songs no list uses any more are deleted afterwards.
    ///
    /// - Parameters:
    ///   - songs: The songs, in list order.
    ///   - collection: The list the songs belong to.
    ///   - revision: The list's change marker, when it has one.
    package func replaceSongs(_ songs: [Song], in collection: SongCollection, revision: String?) async {
        guard !lifecycle.isClosed else { return }
        let key = collection.key
        do {
            try await writer.write { db in
                for song in songs {
                    try Self.upsertSong(db, song: song)
                }
                try db.execute(
                    sql: "DELETE FROM collectionSong WHERE collectionKey = ?",
                    arguments: [key]
                )
                try Self.markRead(db, key: key, revision: revision)
                for (position, song) in songs.enumerated() {
                    try db.execute(
                        sql: """
                            INSERT INTO collectionSong (collectionKey, position, songID)
                            VALUES (?, ?, ?)
                            """,
                        arguments: [key, position, song.id]
                    )
                }
                try Self.deleteOrphanSongs(db)
            }
        } catch {
            log.error("Library songs could not be stored")
        }
    }

    /// Updates one stored song's availability after a track availability event.
    ///
    /// - Parameters:
    ///   - availability: The new availability.
    ///   - songID: The song's client id.
    package func setAvailability(_ availability: Availability, songID: String) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(
                    sql: "UPDATE song SET availability = ? WHERE id = ?",
                    arguments: [availability.rawValue, songID]
                )
            }
        } catch {
            log.error("Library song availability could not be updated")
        }
    }

    // MARK: - Reads

    /// Whether a list was read at least once.
    ///
    /// - Parameter collection: The list's collection.
    /// - Returns: The songs in list order, or nil when the list was never stored.
    package func songs(in collection: SongCollection) -> [Song]? {
        guard !lifecycle.isClosed else { return nil }
        return try? writer.read { db in
            guard try Self.hasCollection(db, key: collection.key) else { return nil }
            return try Self.fetchSongs(db, key: collection.key)
        } ?? nil
    }

    /// The stored change marker of a list.
    ///
    /// - Parameter collection: The list's collection.
    /// - Returns: The marker, or nil when the list was never stored or has none.
    package func revision(of collection: SongCollection) -> String? {
        guard !lifecycle.isClosed else { return nil }
        return try? writer.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT revision FROM collection WHERE key = ?",
                arguments: [collection.key]
            )
        } ?? nil
    }

    /// Observes the playlist list.
    ///
    /// - Returns: A stream that yields nil until the list was read once.
    package func playlists() -> AsyncStream<[Playlist]?> {
        observe { db in
            guard try Self.hasCollection(db, key: ListKey.playlists) else { return nil }
            return try Self.fetchPlaylists(db)
        }
    }

    /// Observes the album list, optionally only one artist's albums.
    ///
    /// - Parameter artistID: Limits the list to albums crediting this artist.
    /// - Returns: A stream that yields nil until the list was read once.
    package func albums(byArtist artistID: String? = nil) -> AsyncStream<[Album]?> {
        observe { db in
            guard try Self.hasCollection(db, key: ListKey.albums) else { return nil }
            return try Self.fetchAlbums(db, artistID: artistID)
        }
    }

    /// Observes the artist list.
    ///
    /// - Returns: A stream that yields nil until the list was read once.
    package func artists() -> AsyncStream<[Artist]?> {
        observe { db in
            guard try Self.hasCollection(db, key: ListKey.artists) else { return nil }
            return try Self.fetchArtists(db)
        }
    }

    /// Observes the recently played list.
    ///
    /// - Returns: A stream that yields nil until the list was read once.
    package func recentItems() -> AsyncStream<[RecentItem]?> {
        observe { db in
            guard try Self.hasCollection(db, key: ListKey.recent) else { return nil }
            return try Self.fetchRecent(db)
        }
    }

    /// Observes one song list.
    ///
    /// - Parameter collection: The list's collection.
    /// - Returns: A stream that yields nil until the list was read once.
    package func songStream(in collection: SongCollection) -> AsyncStream<[Song]?> {
        let key = collection.key
        return observe { db in
            guard try Self.hasCollection(db, key: key) else { return nil }
            return try Self.fetchSongs(db, key: key)
        }
    }

    // MARK: - Player settings and plays

    /// The stored shuffle and repeat choices, or the defaults.
    ///
    /// - Returns: The saved settings, or `PlayerSettings()` when none were saved.
    package func playerSettings() -> PlayerSettings {
        guard !lifecycle.isClosed else { return PlayerSettings() }
        let value = try? writer.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT value FROM setting WHERE key = ?",
                arguments: [Self.playerSettingsKey]
            )
        } ?? nil
        guard let value, let data = value.data(using: .utf8),
              let settings = try? JSONDecoder().decode(PlayerSettings.self, from: data)
        else {
            return PlayerSettings()
        }
        return settings
    }

    /// Saves the shuffle and repeat choices.
    ///
    /// - Parameter settings: The settings to save.
    package func setPlayerSettings(_ settings: PlayerSettings) async {
        guard !lifecycle.isClosed else { return }
        do {
            let data = try JSONEncoder().encode(settings)
            let value = String(decoding: data, as: UTF8.self)
            try await writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO setting (key, value) VALUES (?, ?)
                        ON CONFLICT(key) DO UPDATE SET value = excluded.value
                        """,
                    arguments: [Self.playerSettingsKey, value]
                )
            }
        } catch {
            log.error("Player settings could not be saved")
        }
    }

    /// Stores a counted play before it is sent to the server.
    ///
    /// - Parameter play: The play to store.
    package func addPlay(_ play: PendingPlay) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO pendingPlay (id, songID, startedAt, attempts)
                        VALUES (?, ?, ?, ?)
                        ON CONFLICT(id) DO NOTHING
                        """,
                    arguments: [play.id, play.songID, Self.milliseconds(play.startedAt), play.attempts]
                )
            }
        } catch {
            log.error("A play could not be stored")
        }
    }

    /// The counted plays not yet sent, oldest first.
    ///
    /// - Returns: The pending plays.
    package func pendingPlays() -> [PendingPlay] {
        guard !lifecycle.isClosed else { return [] }
        return (try? writer.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT id, songID, startedAt, attempts FROM pendingPlay ORDER BY startedAt, id"
            ).map { row in
                PendingPlay(
                    id: row["id"],
                    songID: row["songID"],
                    startedAt: Date(timeIntervalSince1970: Double(row["startedAt"] as Int64) / 1000),
                    attempts: row["attempts"]
                )
            }
        }) ?? []
    }

    /// Removes a pending play once it was sent or discarded.
    ///
    /// - Parameter id: The play's id.
    package func removePlay(id: String) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(sql: "DELETE FROM pendingPlay WHERE id = ?", arguments: [id])
            }
        } catch {
            log.error("A pending play could not be removed")
        }
    }

    /// Counts one refused send for a pending play.
    ///
    /// - Parameter id: The play's id.
    package func countAttempt(id: String) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(
                    sql: "UPDATE pendingPlay SET attempts = attempts + 1 WHERE id = ?",
                    arguments: [id]
                )
            }
        } catch {
            log.error("A pending play attempt could not be counted")
        }
    }

    /// Closes the database and removes the account's folder.
    package func erase() {
        guard lifecycle.markClosed() else { return }
        if let pool {
            try? pool.close()
        } else if let queue {
            try? queue.close()
        }
        try? FileManager.default.removeItem(at: accountDirectory)
    }

    // MARK: - Observations

    /// Builds an AsyncStream from a ValueObservation over the database.
    private func observe<Value: Sendable>(
        _ fetch: @escaping @Sendable (Database) throws -> Value
    ) -> AsyncStream<Value> {
        guard !lifecycle.isClosed else {
            return AsyncStream { continuation in
                continuation.finish()
            }
        }
        let writer = self.writer
        let observation = ValueObservation.tracking { db in
            try fetch(db)
        }
        return AsyncStream { continuation in
            let task = Task {
                do {
                    for try await value in observation.values(in: writer) {
                        continuation.yield(value)
                    }
                } catch {
                    // The observation ends when the database closes.
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Opening and migration

    /// The writers an opened store holds.
    private struct Opened {
        let writer: any DatabaseWriter
        let pool: DatabasePool?
        let queue: DatabaseQueue?
    }

    /// Opens the database, recreating it once when it is damaged, and falling
    /// back to an in-memory database when even that fails.
    private static func open(directory: URL, log: HSLog) -> Opened {
        let fileURL = directory.appendingPathComponent(fileName)
        if let pool = attemptOpen(fileURL: fileURL, directory: directory) {
            return Opened(writer: pool, pool: pool, queue: nil)
        }
        log.error("Library database could not be opened; recreating it")
        removeDatabaseFiles(at: fileURL, directory: directory)
        if let pool = attemptOpen(fileURL: fileURL, directory: directory) {
            return Opened(writer: pool, pool: pool, queue: nil)
        }
        log.error("Library database could not be recreated; using memory")
        do {
            let queue = try DatabaseQueue()
            try migrate(queue)
            return Opened(writer: queue, pool: nil, queue: queue)
        } catch {
            let queue = try! DatabaseQueue()
            return Opened(writer: queue, pool: nil, queue: queue)
        }
    }

    /// Prepares the account folder, opens the pool and migrates it.
    ///
    /// - Returns: The opened pool, or nil when opening or migrating failed.
    private static func attemptOpen(fileURL: URL, directory: URL) -> DatabasePool? {
        do {
            try prepareDirectory(directory)
            let pool = try DatabasePool(path: fileURL.path)
            do {
                try migrate(pool)
            } catch {
                try? pool.close()
                return nil
            }
            protectFiles(at: fileURL)
            return pool
        } catch {
            return nil
        }
    }

    /// Creates the account folder with backup exclusion and iOS protection.
    private static func prepareDirectory(_ directory: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: directory.path
        )
        #endif
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Applies the first-user-authentication protection to the database files.
    private static func protectFiles(at fileURL: URL) {
        #if os(iOS)
        let fileManager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = fileURL.path + suffix
            try? fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: path
            )
        }
        #endif
    }

    /// Removes the database file and its SQLite sidecar files.
    private static func removeDatabaseFiles(at fileURL: URL, directory: URL) {
        let fileManager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fileManager.removeItem(atPath: fileURL.path + suffix)
        }
        // The folder holds nothing else before the database exists.
        try? fileManager.removeItem(at: directory)
    }

    /// Registers the schema and migrates the database to its latest version.
    private static func migrate(_ writer: any DatabaseWriter) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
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
                )
                """)
            try db.execute(sql: """
                CREATE TABLE collection (
                    key TEXT PRIMARY KEY NOT NULL,
                    revision TEXT
                )
                """)
            try db.execute(sql: """
                CREATE TABLE collectionSong (
                    collectionKey TEXT NOT NULL REFERENCES collection(key) ON DELETE CASCADE,
                    position INTEGER NOT NULL,
                    songID TEXT NOT NULL REFERENCES song(id) ON DELETE CASCADE,
                    PRIMARY KEY (collectionKey, position)
                )
                """)
            try db.execute(sql: "CREATE INDEX collectionSong_song ON collectionSong(songID)")
            try db.execute(sql: """
                CREATE TABLE playlist (
                    id TEXT PRIMARY KEY NOT NULL,
                    position INTEGER NOT NULL,
                    name TEXT NOT NULL,
                    songCount INTEGER NOT NULL,
                    duration DOUBLE NOT NULL,
                    changed TEXT NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE TABLE album (
                    id TEXT PRIMARY KEY NOT NULL,
                    position INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    artistLine TEXT NOT NULL,
                    edition TEXT,
                    year INTEGER,
                    sortName TEXT
                )
                """)
            try db.execute(sql: """
                CREATE TABLE albumArtist (
                    albumID TEXT NOT NULL REFERENCES album(id) ON DELETE CASCADE,
                    artistID TEXT NOT NULL,
                    position INTEGER NOT NULL,
                    PRIMARY KEY (albumID, artistID)
                )
                """)
            try db.execute(sql: "CREATE INDEX albumArtist_artist ON albumArtist(artistID)")
            try db.execute(sql: """
                CREATE TABLE artist (
                    id TEXT PRIMARY KEY NOT NULL,
                    position INTEGER NOT NULL,
                    name TEXT NOT NULL,
                    indexTitle TEXT NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE TABLE recentItem (
                    position INTEGER PRIMARY KEY NOT NULL,
                    kind TEXT NOT NULL,
                    itemID TEXT NOT NULL,
                    title TEXT NOT NULL,
                    subtitle TEXT NOT NULL,
                    playedAt INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE TABLE pendingPlay (
                    id TEXT PRIMARY KEY NOT NULL,
                    songID TEXT NOT NULL,
                    startedAt INTEGER NOT NULL,
                    attempts INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE TABLE setting (
                    key TEXT PRIMARY KEY NOT NULL,
                    value TEXT NOT NULL
                )
                """)
        }
        try migrator.migrate(writer)
    }

    // MARK: - Row helpers

    /// Whether a list was read at least once.
    private static func hasCollection(_ db: Database, key: String) throws -> Bool {
        try Int64.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM collection WHERE key = ?",
            arguments: [key]
        ) ?? 0 > 0
    }

    /// Records that a list was read at least once, with its change marker.
    private static func markRead(_ db: Database, key: String, revision: String?) throws {
        try db.execute(
            sql: """
                INSERT INTO collection (key, revision) VALUES (:key, :revision)
                ON CONFLICT(key) DO UPDATE SET revision = excluded.revision
                """,
            arguments: ["key": key, "revision": revision]
        )
    }

    /// Inserts a song or updates the stored copy.
    private static func upsertSong(_ db: Database, song: Song) throws {
        let artistsData = try JSONEncoder().encode(song.artists)
        let artists = String(decoding: artistsData, as: UTF8.self)
        try db.execute(
            sql: """
                INSERT INTO song
                    (id, title, artists, albumID, albumTitle, duration, availability, inLibrary, isExplicit, hasImage)
                VALUES
                    (:id, :title, :artists, :albumID, :albumTitle, :duration, :availability, :inLibrary, :isExplicit, :hasImage)
                ON CONFLICT(id) DO UPDATE SET
                    title = excluded.title,
                    artists = excluded.artists,
                    albumID = excluded.albumID,
                    albumTitle = excluded.albumTitle,
                    duration = excluded.duration,
                    availability = excluded.availability,
                    inLibrary = excluded.inLibrary,
                    isExplicit = excluded.isExplicit,
                    hasImage = excluded.hasImage
                """,
            arguments: [
                "id": song.id,
                "title": song.title,
                "artists": artists,
                "albumID": song.albumID,
                "albumTitle": song.albumTitle,
                "duration": song.duration,
                "availability": song.availability.rawValue,
                "inLibrary": song.inLibrary,
                "isExplicit": song.isExplicit,
                "hasImage": song.hasImage,
            ]
        )
    }

    /// Deletes songs no song list refers to any more.
    private static func deleteOrphanSongs(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM song WHERE NOT EXISTS (
                SELECT 1 FROM collectionSong WHERE collectionSong.songID = song.id
            )
            """)
    }

    /// Reads the playlist list.
    private static func fetchPlaylists(_ db: Database) throws -> [Playlist] {
        try Row.fetchAll(
            db,
            sql: "SELECT id, name, songCount, duration, changed FROM playlist ORDER BY position"
        ).map { row in
            Playlist(
                id: row["id"],
                name: row["name"],
                songCount: row["songCount"],
                duration: row["duration"],
                changed: row["changed"]
            )
        }
    }

    /// Reads the album list, optionally only one artist's albums.
    private static func fetchAlbums(_ db: Database, artistID: String?) throws -> [Album] {
        let rows: [Row]
        if let artistID {
            rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, title, artistLine, edition, year, sortName FROM album
                    WHERE id IN (SELECT albumID FROM albumArtist WHERE artistID = ?)
                    ORDER BY position
                    """,
                arguments: [artistID]
            )
        } else {
            rows = try Row.fetchAll(
                db,
                sql: "SELECT id, title, artistLine, edition, year, sortName FROM album ORDER BY position"
            )
        }
        let artistRows = try Row.fetchAll(
            db,
            sql: "SELECT albumID, artistID FROM albumArtist ORDER BY albumID, position"
        )
        var artistsByAlbum: [String: [String]] = [:]
        for artistRow in artistRows {
            let albumID: String = artistRow["albumID"]
            let id: String = artistRow["artistID"]
            artistsByAlbum[albumID, default: []].append(id)
        }
        return rows.map { row in
            let id: String = row["id"]
            return Album(
                id: id,
                title: row["title"],
                artistLine: row["artistLine"],
                edition: row["edition"],
                year: row["year"],
                sortName: row["sortName"],
                artistIDs: artistsByAlbum[id] ?? []
            )
        }
    }

    /// Reads the artist list.
    private static func fetchArtists(_ db: Database) throws -> [Artist] {
        try Row.fetchAll(
            db,
            sql: "SELECT id, name, indexTitle FROM artist ORDER BY position"
        ).map { row in
            Artist(id: row["id"], name: row["name"], indexTitle: row["indexTitle"])
        }
    }

    /// Reads the recently played list.
    private static func fetchRecent(_ db: Database) throws -> [RecentItem] {
        try Row.fetchAll(
            db,
            sql: "SELECT kind, itemID, title, subtitle, playedAt FROM recentItem ORDER BY position"
        ).compactMap { row in
            let rawKind: String = row["kind"]
            guard let kind = RecentItem.Kind(rawValue: rawKind) else { return nil }
            return RecentItem(
                kind: kind,
                itemID: row["itemID"],
                title: row["title"],
                subtitle: row["subtitle"],
                playedAt: Date(timeIntervalSince1970: Double(row["playedAt"] as Int64) / 1000)
            )
        }
    }

    /// Reads one song list in list order.
    private static func fetchSongs(_ db: Database, key: String) throws -> [Song] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT song.id, song.title, song.artists, song.albumID, song.albumTitle, song.duration,
                       song.availability, song.inLibrary, song.isExplicit, song.hasImage
                FROM collectionSong
                JOIN song ON song.id = collectionSong.songID
                WHERE collectionSong.collectionKey = ?
                ORDER BY collectionSong.position
                """,
            arguments: [key]
        )
        return rows.map { row in
            let artistsJSON: String = row["artists"]
            let artists = (try? JSONDecoder().decode(
                [ArtistCredit].self,
                from: Data(artistsJSON.utf8)
            )) ?? []
            let rawAvailability: String = row["availability"]
            return Song(
                id: row["id"],
                title: row["title"],
                artists: artists,
                albumID: row["albumID"],
                albumTitle: row["albumTitle"],
                duration: row["duration"],
                availability: Availability(rawValue: rawAvailability),
                inLibrary: row["inLibrary"],
                isExplicit: row["isExplicit"],
                hasImage: row["hasImage"]
            )
        }
    }

    /// Converts a date to unix milliseconds.
    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}

/// A thread-safe closed flag so a store stops touching a closed database.
private final class Lifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    /// Whether the store was closed by `erase()`.
    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// Marks the store closed.
    ///
    /// - Returns: True for the first call only.
    func markClosed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if closed { return false }
        closed = true
        return true
    }
}

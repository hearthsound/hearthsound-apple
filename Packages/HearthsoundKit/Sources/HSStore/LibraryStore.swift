// SPDX-License-Identifier: MPL-2.0
// LibraryStore: the per-account SQLite library database, its schema and observations.
import Foundation
import GRDB
import HSModel
import HSTransport

/// The key one stored JSON page lives under in the `page` table.
package struct PageKey: Hashable, Sendable {
    /// The key's stored text.
    package let rawValue: String

    /// Creates a page key from its text.
    ///
    /// - Parameter rawValue: The stored key.
    package init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    /// One album's page.
    ///
    /// - Parameter id: The album's client id.
    /// - Returns: The key `album:<id>`.
    package static func album(_ id: String) -> PageKey {
        PageKey("album:\(id)")
    }

    /// One artist's page.
    ///
    /// - Parameter id: The artist's client id.
    /// - Returns: The key `artist:<id>`.
    package static func artist(_ id: String) -> PageKey {
        PageKey("artist:\(id)")
    }

    /// One album list.
    ///
    /// - Parameter order: The sort order or genre the list is in.
    /// - Returns: `albums:<sort>` or `albums:genre:<name>`.
    package static func albums(_ order: AlbumOrder) -> PageKey {
        switch order {
        case .sorted(let sort):
            return PageKey("albums:\(sort.rawValue)")
        case .genre(let name):
            return PageKey("albums:genre:\(name)")
        }
    }

    /// One artist list.
    ///
    /// - Parameter sort: The sort order the list is in.
    /// - Returns: `artists:<sort>`.
    package static func artists(_ sort: ArtistSort) -> PageKey {
        PageKey("artists:\(sort.rawValue)")
    }

    /// One Home shelf.
    ///
    /// - Parameter section: The section the shelf belongs to.
    /// - Returns: `home:<section>`.
    package static func home(_ section: HomeSection) -> PageKey {
        PageKey("home:\(section.rawValue)")
    }

    /// One Home section's full list.
    ///
    /// - Parameter section: The section the list belongs to.
    /// - Returns: `home-list:<section>`.
    package static func homeList(_ section: HomeSection) -> PageKey {
        PageKey("home-list:\(section.rawValue)")
    }

    /// The genre list.
    package static let genres = PageKey("genres")

    /// The key under which a downloaded song's lyrics answer is stored.
    ///
    /// - Parameter songID: The song's client id.
    /// - Returns: The key `lyrics:<id>`.
    package static func lyrics(_ songID: String) -> PageKey {
        PageKey("lyrics:\(songID)")
    }
}

/// One song kept on the phone for offline playing.
package struct KeptSongRow: Sendable, Equatable {
    /// The song's client id.
    package let songID: String
    /// The file's name in the songs folder.
    package let fileName: String
    /// The kept file's size in bytes.
    package let byteCount: Int64
    /// Whether the kept file is a transcode rather than the stored file.
    package let isTranscode: Bool
    /// The stored file the song had when it was kept, for the quality label and the server check.
    package let file: StoredFile
    /// When the song was last played, in milliseconds since the reference date.
    package let lastPlayedAt: Int64
    /// Whether the row is a download rather than a kept copy for playing again.
    package let isDownload: Bool
    /// Whether a download is out of date and should be fetched again.
    package let isOutdated: Bool

    /// Creates a kept-song row.
    ///
    /// - Parameters:
    ///   - songID: The song's client id.
    ///   - fileName: The file's name in the songs folder.
    ///   - byteCount: The kept file's size in bytes.
    ///   - isTranscode: Whether the kept file is a transcode.
    ///   - file: The stored file the song had when it was kept.
    ///   - lastPlayedAt: When the song was last played, in milliseconds.
    ///   - isDownload: Whether the row is a download.
    ///   - isOutdated: Whether the download should be fetched again.
    package init(
        songID: String,
        fileName: String,
        byteCount: Int64,
        isTranscode: Bool,
        file: StoredFile,
        lastPlayedAt: Int64,
        isDownload: Bool = false,
        isOutdated: Bool = false
    ) {
        self.songID = songID
        self.fileName = fileName
        self.byteCount = byteCount
        self.isTranscode = isTranscode
        self.file = file
        self.lastPlayedAt = lastPlayedAt
        self.isDownload = isDownload
        self.isOutdated = isOutdated
    }
}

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
    let writer: any DatabaseWriter
    private let pool: DatabasePool?
    private let queue: DatabaseQueue?
    let lifecycle = Lifecycle()
    /// Whether the database file was damaged and replaced or kept in memory.
    package let wasRecreated: Bool
    /// Whether the store runs in memory because no database file could be opened.
    package let isInMemory: Bool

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
        self.wasRecreated = opened.wasRecreated
        self.isInMemory = opened.isInMemory
    }

    // MARK: - List writes

    /// Replaces the stored playlist list and drops song lists of removed playlists.
    ///
    /// - Parameter playlists: The playlist list, in display order.
    package func replacePlaylists(_ playlists: [Playlist]) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                let encoder = JSONEncoder()
                let insert = try db.cachedStatement(sql: """
                    INSERT INTO playlist
                        (id, position, name, songCount, duration, changed, covers, generatedBy, expiresAt,
                         owner, isPublic, isTemporary)
                    VALUES
                        (:id, :position, :name, :songCount, :duration, :changed, :covers, :generatedBy, :expiresAt,
                         :owner, :isPublic, :isTemporary)
                    """)
                try db.execute(sql: "DELETE FROM playlist")
                for (position, playlist) in playlists.enumerated() {
                    let coversData = try encoder.encode(playlist.covers)
                    try insert.execute(arguments: [
                        "id": playlist.id,
                        "position": position,
                        "name": playlist.name,
                        "songCount": playlist.songCount,
                        "duration": playlist.duration,
                        "changed": playlist.changed,
                        "covers": String(decoding: coversData, as: UTF8.self),
                        "generatedBy": playlist.generatedBy,
                        "expiresAt": playlist.expiresAt.map(Self.milliseconds),
                        "owner": playlist.owner,
                        "isPublic": playlist.isPublic,
                        "isTemporary": playlist.isTemporary,
                    ])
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

    /// Removes one deleted playlist with its song list and its Recently Played entry.
    ///
    /// - Parameter id: The playlist's client id.
    package func removePlaylist(_ id: String) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(sql: "DELETE FROM playlist WHERE id = ?", arguments: [id])
                try db.execute(
                    sql: "DELETE FROM collection WHERE key = ?",
                    arguments: [ListKey.playlistPrefix + id]
                )
                try db.execute(
                    sql: "DELETE FROM recentItem WHERE kind = ? AND itemID = ?",
                    arguments: [RecentItem.Kind.playlist.rawValue, id]
                )
                try Self.deleteOrphanSongs(db)
            }
        } catch {
            log.error("A deleted playlist could not be removed from the library")
        }
    }

    /// Replaces the stored album list. Albums the list no longer holds leave the library.
    ///
    /// - Parameters:
    ///   - albums: The albums, in display order.
    ///   - unsettled: The ids whose stored library membership is newer than the list.
    package func replaceAlbums(_ albums: [Album], unsettled: Set<String> = []) async {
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
                let ids = unsettled.union(albums.map(\.id))
                let stale = try String.fetchAll(
                    db,
                    sql: """
                        SELECT id FROM entityStatus
                        WHERE substr(id, 1, 3) = 'al_' AND (inLibrary IS NULL OR inLibrary <> 0)
                        """
                )
                for id in stale where !ids.contains(id) {
                    try db.execute(
                        sql: "UPDATE entityStatus SET inLibrary = 0 WHERE id = ?",
                        arguments: [id]
                    )
                }
                try Self.markRead(db, key: ListKey.albums, revision: nil)
                try Self.applyPending(db)
            }
        } catch {
            log.error("Library albums could not be stored")
        }
    }

    /// Replaces the stored artist list. Artists the list no longer holds leave the library.
    ///
    /// - Parameters:
    ///   - artists: The artists, in display order.
    ///   - unsettled: The ids whose stored library membership is newer than the list.
    package func replaceArtists(_ artists: [Artist], unsettled: Set<String> = []) async {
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
                let ids = unsettled.union(artists.map(\.id))
                let stale = try String.fetchAll(
                    db,
                    sql: """
                        SELECT id FROM entityStatus
                        WHERE substr(id, 1, 3) = 'ar_' AND (inLibrary IS NULL OR inLibrary <> 0)
                        """
                )
                for id in stale where !ids.contains(id) {
                    try db.execute(
                        sql: "UPDATE entityStatus SET inLibrary = 0 WHERE id = ?",
                        arguments: [id]
                    )
                }
                try Self.markRead(db, key: ListKey.artists, revision: nil)
                try Self.applyPending(db)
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
                let encoder = JSONEncoder()
                let insert = try db.cachedStatement(sql: """
                    INSERT INTO recentItem
                        (position, kind, itemID, title, subtitle, playedAt, covers, songCount, edition, year)
                    VALUES
                        (:position, :kind, :itemID, :title, :subtitle, :playedAt, :covers, :songCount, :edition, :year)
                    """)
                try db.execute(sql: "DELETE FROM recentItem")
                for (position, item) in items.enumerated() {
                    let coversData = try encoder.encode(item.covers)
                    try insert.execute(arguments: [
                        "position": position,
                        "kind": item.kind.rawValue,
                        "itemID": item.itemID,
                        "title": item.title,
                        "subtitle": item.subtitle,
                        "playedAt": Self.milliseconds(item.playedAt),
                        "covers": String(decoding: coversData, as: UTF8.self),
                        "songCount": item.songCount,
                        "edition": item.edition,
                        "year": item.year,
                    ])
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
    ///   - keepsDetails: Whether to keep the stored explicit flag of songs
    ///     already present. The queue endpoint carries no explicit flag, and its
    ///     songs' library membership is read from the availability endpoint.
    package func replaceSongs(
        _ songs: [Song],
        in collection: SongCollection,
        revision: String?,
        keepsDetails: Bool = false
    ) async {
        guard !lifecycle.isClosed else { return }
        let key = collection.key
        do {
            try await writer.write { db in
                let encoder = JSONEncoder()
                let upsert = try Self.upsertStatement(db, keepsDetails: keepsDetails)
                for song in songs {
                    try Self.upsertSong(song, using: upsert, encoder: encoder)
                }
                try db.execute(
                    sql: "DELETE FROM collectionSong WHERE collectionKey = ?",
                    arguments: [key]
                )
                try Self.markRead(db, key: key, revision: revision)
                let insert = try db.cachedStatement(sql: """
                    INSERT INTO collectionSong (collectionKey, position, songID)
                    VALUES (?, ?, ?)
                    """)
                for (position, song) in songs.enumerated() {
                    try insert.execute(arguments: [key, position, song.id])
                }
                try Self.deleteOrphanSongs(db)
                try Self.applyPending(db)
            }
        } catch {
            log.error("Library songs could not be stored")
        }
    }

    /// Replaces one stored JSON page and prunes old entity pages.
    ///
    /// Writing an `album:` or `artist:` page keeps only the 200 newest entity
    /// pages and drops the song lists that belong to the removed ones.
    ///
    /// - Parameters:
    ///   - value: The page to store.
    ///   - key: The key the page lives under.
    package func replacePage<V: Codable & Sendable>(_ value: V, key: PageKey) async {
        guard !lifecycle.isClosed else { return }
        do {
            let data = try JSONEncoder().encode(value)
            let raw = String(decoding: data, as: UTF8.self)
            let storedAt = Self.milliseconds(Date())
            try await writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO page (key, value, storedAt) VALUES (?, ?, ?)
                        ON CONFLICT(key) DO UPDATE SET value = excluded.value, storedAt = excluded.storedAt
                        """,
                    arguments: [key.rawValue, raw, storedAt]
                )
                if key.rawValue.hasPrefix("album:") || key.rawValue.hasPrefix("artist:") {
                    try Self.pruneEntityPages(db)
                }
                try Self.applyPending(db)
            }
        } catch {
            log.error("A library page could not be stored")
        }
    }

    /// Applies one optimistic change to the stored songs and entity pages.
    ///
    /// - Parameter change: The change to apply.
    package func apply(_ change: EntityChange) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try Self.applyChange(db, change)
            }
        } catch {
            log.error("A library change could not be stored")
        }
    }

    /// Applies one change to the database, including the stored Liked Songs list for a like.
    ///
    /// - Parameters:
    ///   - db: The database.
    ///   - change: The change to apply.
    /// - Throws: A database error.
    static func applyChange(_ db: Database, _ change: EntityChange) throws {
        if change.id.hasPrefix("tr_") {
            if let feedback = change.feedback, let inLibrary = change.inLibrary {
                try db.execute(
                    sql: """
                        UPDATE song SET liked = ?, disliked = ?, rating = ?, inLibrary = ?
                        WHERE id = ?
                        """,
                    arguments: [feedback.isLiked, feedback.isDisliked, feedback.rating, inLibrary, change.id]
                )
            } else if let feedback = change.feedback {
                try db.execute(
                    sql: "UPDATE song SET liked = ?, disliked = ?, rating = ? WHERE id = ?",
                    arguments: [feedback.isLiked, feedback.isDisliked, feedback.rating, change.id]
                )
            } else if let inLibrary = change.inLibrary {
                try db.execute(
                    sql: "UPDATE song SET inLibrary = ? WHERE id = ?",
                    arguments: [inLibrary, change.id]
                )
            }
            if let feedback = change.feedback {
                try Self.updateLikedList(db, songID: change.id, isLiked: feedback.isLiked)
            }
        } else if change.id.hasPrefix("al_") {
            try Self.applyEntityStatus(db, change: change)
            let key = PageKey.album(change.id).rawValue
            guard let raw = try String.fetchOne(
                db,
                sql: "SELECT value FROM page WHERE key = ?",
                arguments: [key]
            ), let detail = try? JSONDecoder().decode(AlbumDetail.self, from: Data(raw.utf8)) else {
                return
            }
            try Self.updatePage(db, key: key, value: detail.applying(change))
        } else if change.id.hasPrefix("ar_") {
            try Self.applyEntityStatus(db, change: change)
            let key = PageKey.artist(change.id).rawValue
            guard let raw = try String.fetchOne(
                db,
                sql: "SELECT value FROM page WHERE key = ?",
                arguments: [key]
            ), let detail = try? JSONDecoder().decode(ArtistDetail.self, from: Data(raw.utf8)) else {
                return
            }
            try Self.updatePage(db, key: key, value: detail.applying(change))
        }
    }

    /// Adds a liked song to the stored Liked Songs list, or removes an unliked one.
    ///
    /// Nothing changes when the list was never stored.
    ///
    /// - Parameters:
    ///   - db: The database.
    ///   - songID: The song's client id.
    ///   - isLiked: Whether the song is liked.
    /// - Throws: A database error.
    private static func updateLikedList(_ db: Database, songID: String, isLiked: Bool) throws {
        let key = SongCollection.liked.key
        guard try Self.hasCollection(db, key: key) else { return }
        let stored = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM song WHERE id = ?",
            arguments: [songID]
        ) ?? 0
        guard stored > 0 else { return }
        if isLiked {
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM collectionSong WHERE collectionKey = ? AND songID = ?",
                arguments: [key, songID]
            ) ?? 0
            guard exists == 0 else { return }
            let first = try Int.fetchOne(
                db,
                sql: "SELECT MIN(position) FROM collectionSong WHERE collectionKey = ?",
                arguments: [key]
            ) ?? 0
            try db.execute(
                sql: "INSERT INTO collectionSong (collectionKey, position, songID) VALUES (?, ?, ?)",
                arguments: [key, first - 1, songID]
            )
            return
        }
        try db.execute(
            sql: "DELETE FROM collectionSong WHERE collectionKey = ? AND songID = ?",
            arguments: [key, songID]
        )
        let remaining = try String.fetchAll(
            db,
            sql: """
                SELECT songID FROM collectionSong WHERE collectionKey = ?
                ORDER BY position, rowid
                """,
            arguments: [key]
        )
        try db.execute(
            sql: "DELETE FROM collectionSong WHERE collectionKey = ?",
            arguments: [key]
        )
        let insert = try db.cachedStatement(sql: """
            INSERT INTO collectionSong (collectionKey, position, songID) VALUES (?, ?, ?)
            """)
        for (position, id) in remaining.enumerated() {
            try insert.execute(arguments: [key, position, id])
        }
    }

    /// Applies every pending like, rating and library change to the database, oldest first.
    ///
    /// - Parameter db: The database.
    /// - Throws: A database error.
    static func applyPending(_ db: Database) throws {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT entityID, aspect, value FROM pendingChange
                ORDER BY changedAt, entityID, aspect
                """
        )
        let decoder = JSONDecoder()
        var songs: [String: (liked: Bool, disliked: Bool, rating: Int, inLibrary: Bool)] = [:]
        var statuses: [String: (liked: Bool, disliked: Bool, rating: Int, inLibrary: Bool?)] = [:]
        for row in rows {
            let id: String = row["entityID"]
            let aspect: String = row["aspect"]
            let value: String = row["value"]
            switch aspect {
            case "like", "rating":
                var current: Feedback
                if id.hasPrefix("tr_") {
                    if let cached = songs[id] {
                        current = Feedback(isLiked: cached.liked, isDisliked: cached.disliked, rating: cached.rating)
                    } else {
                        current = try Self.songFeedback(db, id: id) ?? Feedback()
                    }
                    if aspect == "like" {
                        current = current.with(
                            liked: value == "like",
                            disliked: value == "dislike"
                        )
                    } else {
                        current = current.with(rating: Int(value) ?? 0)
                    }
                    let inLibrary: Bool
                    if let cached = songs[id] {
                        inLibrary = cached.inLibrary
                    } else {
                        inLibrary = try Self.songInLibrary(db, id: id) ?? false
                    }
                    songs[id] = (current.isLiked, current.isDisliked, current.rating, inLibrary)
                } else {
                    if let cached = statuses[id] {
                        current = Feedback(isLiked: cached.liked, isDisliked: cached.disliked, rating: cached.rating)
                    } else {
                        current = try Self.statusFeedback(db, id: id) ?? Feedback()
                    }
                    if aspect == "like" {
                        current = current.with(
                            liked: value == "like",
                            disliked: value == "dislike"
                        )
                    } else {
                        current = current.with(rating: Int(value) ?? 0)
                    }
                    let inLibrary: Bool?
                    if let cached = statuses[id] {
                        inLibrary = cached.inLibrary
                    } else {
                        inLibrary = try Self.statusInLibrary(db, id: id)
                    }
                    statuses[id] = (current.isLiked, current.isDisliked, current.rating, inLibrary)
                }
            case "library":
                let flag = value == "1"
                if id.hasPrefix("tr_") {
                    if let cached = songs[id] {
                        songs[id] = (cached.liked, cached.disliked, cached.rating, flag)
                    } else {
                        let feedback = try Self.songFeedback(db, id: id) ?? Feedback()
                        songs[id] = (feedback.isLiked, feedback.isDisliked, feedback.rating, flag)
                    }
                } else {
                    if let cached = statuses[id] {
                        statuses[id] = (cached.liked, cached.disliked, cached.rating, flag)
                    } else {
                        let feedback = try Self.statusFeedback(db, id: id) ?? Feedback()
                        statuses[id] = (feedback.isLiked, feedback.isDisliked, feedback.rating, flag)
                    }
                }
            default:
                break
            }
        }
        _ = decoder
        for (id, value) in songs {
            try db.execute(
                sql: """
                    UPDATE song SET liked = ?, disliked = ?, rating = ?, inLibrary = ?
                    WHERE id = ?
                    """,
                arguments: [value.liked, value.disliked, value.rating, value.inLibrary, id]
            )
            try Self.updateLikedList(db, songID: id, isLiked: value.liked)
        }
        for (id, value) in statuses {
            let existing = try Self.fetchEntityStatuses(db)[id] ?? EntityStatus()
            let merged = EntityStatus(
                feedback: Feedback(isLiked: value.liked, isDisliked: value.disliked, rating: value.rating),
                inLibrary: value.inLibrary ?? existing.inLibrary
            )
            try Self.writeEntityStatus(db, id: id, status: merged)
            try Self.applyChange(db, EntityChange(
                id: id,
                feedback: merged.feedback,
                inLibrary: merged.inLibrary
            ))
        }
    }

    /// One stored song's feedback.
    ///
    /// - Parameters:
    ///   - db: The database.
    ///   - id: The song's client id.
    /// - Returns: The feedback, or nil when the song row is not stored.
    /// - Throws: A database error.
    private static func songFeedback(_ db: Database, id: String) throws -> Feedback? {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT liked, disliked, rating FROM song WHERE id = ?",
            arguments: [id]
        ) else { return nil }
        return Feedback(
            isLiked: row["liked"] as Bool,
            isDisliked: row["disliked"] as Bool,
            rating: row["rating"] as Int
        )
    }

    /// Whether a stored song is in the library.
    ///
    /// - Parameters:
    ///   - db: The database.
    ///   - id: The song's client id.
    /// - Returns: The stored membership, or nil when the song row is not stored.
    /// - Throws: A database error.
    private static func songInLibrary(_ db: Database, id: String) throws -> Bool? {
        try Bool.fetchOne(db, sql: "SELECT inLibrary FROM song WHERE id = ?", arguments: [id])
    }

    /// One stored entity's feedback.
    ///
    /// - Parameters:
    ///   - db: The database.
    ///   - id: The entity's client id.
    /// - Returns: The feedback, or nil when the entity status is not stored.
    /// - Throws: A database error.
    private static func statusFeedback(_ db: Database, id: String) throws -> Feedback? {
        guard let status = try Self.fetchEntityStatuses(db)[id] else { return nil }
        return status.feedback
    }

    /// One stored entity's library membership.
    ///
    /// - Parameters:
    ///   - db: The database.
    ///   - id: The entity's client id.
    /// - Returns: The membership, or nil when it was never stored.
    /// - Throws: A database error.
    private static func statusInLibrary(_ db: Database, id: String) throws -> Bool? {
        try Self.fetchEntityStatuses(db)[id]?.inLibrary
    }

    /// Saves the opinions and library memberships read from the server.
    ///
    /// Rows that did not change are not written, and a nil library membership
    /// keeps what was stored.
    ///
    /// - Parameter statuses: The statuses by entity id.
    package func saveStatuses(_ statuses: [String: EntityStatus]) async {
        guard !lifecycle.isClosed, !statuses.isEmpty else { return }
        do {
            try await writer.write { db in
                let stored = try Self.fetchEntityStatuses(db)
                for (id, status) in statuses {
                    let existing = stored[id] ?? EntityStatus()
                    let merged = EntityStatus(
                        feedback: status.feedback,
                        inLibrary: status.inLibrary ?? existing.inLibrary
                    )
                    if stored[id] == merged { continue }
                    try Self.writeEntityStatus(db, id: id, status: merged)
                }
                try Self.applyPending(db)
            }
        } catch {
            log.error("Entity statuses could not be stored")
        }
    }

    /// Clears likes on album and artist statuses that are not in the given set
    /// of liked ids.
    ///
    /// - Parameter ids: Every album and artist id the server reports as liked.
    package func clearLikes(except ids: Set<String>) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                let stored = try Self.fetchEntityStatuses(db)
                for (id, status) in stored where status.feedback.isLiked && !ids.contains(id) {
                    guard id.hasPrefix("al_") || id.hasPrefix("ar_") else { continue }
                    try db.execute(
                        sql: "UPDATE entityStatus SET liked = 0 WHERE id = ?",
                        arguments: [id]
                    )
                }
                try Self.applyPending(db)
            }
        } catch {
            log.error("Entity likes could not be cleared")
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
        if case .downloaded = collection {
            return (try? writer.read { db in
                try Self.fetchDownloadedSongs(db)
            }) ?? []
        }
        return try? writer.read { db in
            guard try Self.hasCollection(db, key: collection.key) else { return nil }
            return try Self.fetchSongs(db, key: collection.key)
        } ?? nil
    }

    /// Reads the stored rows of the given songs.
    ///
    /// - Parameter ids: The songs' client ids.
    /// - Returns: The songs whose rows are stored, in the table's order.
    package func songs(ids: [String]) -> [Song] {
        guard !ids.isEmpty, !lifecycle.isClosed else { return [] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        do {
            return try writer.read { db in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT id, title, artists, albumID, albumTitle, duration,
                               availability, inLibrary, isExplicit, hasImage, liked, disliked, rating
                        FROM song WHERE id IN (\(placeholders))
                        """,
                    arguments: StatementArguments(ids)
                )
                let decoder = JSONDecoder()
                return rows.map { Self.song(from: $0, decoder: decoder) }
            }
        } catch {
            return []
        }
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

    /// Reads the stored playlist list once.
    ///
    /// - Returns: The playlists in display order, or nil when the list was
    ///   never stored.
    package func storedPlaylists() -> [Playlist]? {
        guard !lifecycle.isClosed else { return nil }
        return try? writer.read { db in
            guard try Self.hasCollection(db, key: ListKey.playlists) else { return nil }
            return try Self.fetchPlaylists(db)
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

    /// Observes the stored opinions and library memberships of albums and artists.
    ///
    /// - Returns: A stream that yields the statuses by entity id.
    package func entityStatuses() -> AsyncStream<[String: EntityStatus]> {
        observe { db in
            try Self.fetchEntityStatuses(db)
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
        if case .downloaded = collection {
            return observe { db -> [Song]? in
                try Self.fetchDownloadedSongs(db)
            }
        }
        let key = collection.key
        return observe { db in
            guard try Self.hasCollection(db, key: key) else { return nil }
            return try Self.fetchSongs(db, key: key)
        }
    }

    /// Observes one song list grouped into letter sections off the main thread.
    ///
    /// Only the library's title order is indexed by letter; every other list
    /// is one unsectioned section.
    ///
    /// - Parameter collection: The list's collection.
    /// - Returns: A stream that yields nil until the list was read once.
    package func songList(in collection: SongCollection) -> AsyncStream<SongList?> {
        if case .downloaded = collection {
            return observe { db -> SongList? in
                SongList(songs: try Self.fetchDownloadedSongs(db), indexed: true)
            }
        }
        let key = collection.key
        let indexed: Bool
        if case .library(.sorted(.title)) = collection {
            indexed = true
        } else {
            indexed = false
        }
        return observe { db -> SongList? in
            guard try Self.hasCollection(db, key: key) else { return nil }
            let songs = try Self.fetchSongs(db, key: key)
            return SongList(songs: songs, indexed: indexed)
        }
    }

    /// Removes one stored JSON page.
    ///
    /// - Parameter key: The page's key.
    package func removePage(_ key: PageKey) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(sql: "DELETE FROM page WHERE key = ?", arguments: [key.rawValue])
            }
        } catch {
            log.error("A library page could not be removed")
        }
    }

    /// Reads one stored JSON page once.
    ///
    /// - Parameters:
    ///   - type: The page's value type.
    ///   - key: The page's key.
    /// - Returns: The decoded page, or nil when nothing is stored or it no longer decodes.
    package func storedPage<V: Decodable>(_ type: V.Type, key: PageKey) -> V? {
        guard !lifecycle.isClosed else { return nil }
        let raw = try? writer.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT value FROM page WHERE key = ?",
                arguments: [key.rawValue]
            )
        } ?? nil
        guard let raw else { return nil }
        return try? JSONDecoder().decode(V.self, from: Data(raw.utf8))
    }

    /// Observes one stored JSON page.
    ///
    /// Stored JSON that no longer decodes yields nil, as when nothing was
    /// stored.
    ///
    /// - Parameters:
    ///   - type: The page's value type.
    ///   - key: The key the page lives under.
    /// - Returns: A stream that yields nil until the page was stored.
    package func page<V: Codable & Equatable & Sendable>(
        _ type: V.Type,
        key: PageKey
    ) -> AsyncStream<V?> {
        let rawKey = key.rawValue
        return observe { db -> V? in
            guard let raw = try String.fetchOne(
                db,
                sql: "SELECT value FROM page WHERE key = ?",
                arguments: [rawKey]
            ) else { return nil }
            return try? JSONDecoder().decode(V.self, from: Data(raw.utf8))
        }
    }

    /// Reads one stored JSON setting.
    ///
    /// - Parameters:
    ///   - type: The setting's value type.
    ///   - key: The setting's key.
    /// - Returns: The decoded value, or nil when absent or unreadable.
    package func setting<V: Codable>(_ type: V.Type, key: String) -> V? {
        guard !lifecycle.isClosed else { return nil }
        let value = try? writer.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT value FROM setting WHERE key = ?",
                arguments: [key]
            )
        } ?? nil
        guard let value, let data = value.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(V.self, from: data)
    }

    /// Saves one JSON setting.
    ///
    /// - Parameters:
    ///   - value: The value to store.
    ///   - key: The setting's key.
    package func setSetting<V: Codable & Sendable>(_ value: V, key: String) async {
        guard !lifecycle.isClosed else { return }
        do {
            let data = try JSONEncoder().encode(value)
            let raw = String(decoding: data, as: UTF8.self)
            try await writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO setting (key, value) VALUES (?, ?)
                        ON CONFLICT(key) DO UPDATE SET value = excluded.value
                        """,
                    arguments: [key, raw]
                )
            }
        } catch {
            log.error("A setting could not be saved")
        }
    }

    // MARK: - Player settings and plays

    /// The stored shuffle and repeat choices, or the defaults.
    ///
    /// - Returns: The saved settings, or `PlayerSettings()` when none were saved.
    package func playerSettings() -> PlayerSettings {
        setting(PlayerSettings.self, key: Self.playerSettingsKey) ?? PlayerSettings()
    }

    /// Saves the shuffle and repeat choices.
    ///
    /// - Parameter settings: The settings to save.
    package func setPlayerSettings(_ settings: PlayerSettings) async {
        await setSetting(settings, key: Self.playerSettingsKey)
    }

    // MARK: - Kept songs

    /// Every kept song, oldest played first.
    ///
    /// - Returns: The rows, ordered by when they were last played.
    package func keptSongs() -> [KeptSongRow] {
        guard !lifecycle.isClosed else { return [] }
        let rows = (try? writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT songID, fileName, byteCount, isTranscode, file, lastPlayedAt, isDownload, isOutdated
                    FROM keptSong ORDER BY lastPlayedAt, songID
                    """
            )
        }) ?? []
        return rows.compactMap(Self.keptSongRow)
    }

    /// One kept song.
    ///
    /// - Parameter songID: The song's client id.
    /// - Returns: The row, or nil when the song is not kept.
    package func keptSong(songID: String) -> KeptSongRow? {
        guard !lifecycle.isClosed else { return nil }
        let row = try? writer.read { db in
            try Row.fetchOne(
                db,
                sql: """
                    SELECT songID, fileName, byteCount, isTranscode, file, lastPlayedAt, isDownload, isOutdated
                    FROM keptSong WHERE songID = ?
                    """,
                arguments: [songID]
            )
        } ?? nil
        return row.flatMap(Self.keptSongRow)
    }

    /// Saves a kept song, replacing the row of the same song.
    ///
    /// - Parameter row: The row to save.
    package func saveKeptSong(_ row: KeptSongRow) async {
        guard !lifecycle.isClosed else { return }
        guard let file = Self.encodeStoredFile(row.file) else { return }
        do {
            try await writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO keptSong (songID, fileName, byteCount, isTranscode, file, lastPlayedAt, isDownload, isOutdated)
                        VALUES (:songID, :fileName, :byteCount, :isTranscode, :file, :lastPlayedAt, :isDownload, :isOutdated)
                        ON CONFLICT(songID) DO UPDATE SET
                            fileName = excluded.fileName,
                            byteCount = excluded.byteCount,
                            isTranscode = excluded.isTranscode,
                            file = excluded.file,
                            lastPlayedAt = excluded.lastPlayedAt,
                            isDownload = excluded.isDownload,
                            isOutdated = excluded.isOutdated
                        """,
                    arguments: [
                        "songID": row.songID,
                        "fileName": row.fileName,
                        "byteCount": row.byteCount,
                        "isTranscode": row.isTranscode,
                        "file": file,
                        "lastPlayedAt": row.lastPlayedAt,
                        "isDownload": row.isDownload,
                        "isOutdated": row.isOutdated,
                    ]
                )
            }
        } catch {
            log.error("A kept song could not be saved")
        }
    }

    /// Removes a kept song's row.
    ///
    /// - Parameter songID: The song's client id.
    package func removeKeptSong(songID: String) async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(sql: "DELETE FROM keptSong WHERE songID = ?", arguments: [songID])
            }
        } catch {
            log.error("A kept song could not be removed")
        }
    }

    /// Removes every kept song's row.
    package func removeAllKeptSongs() async {
        guard !lifecycle.isClosed else { return }
        do {
            try await writer.write { db in
                try db.execute(sql: "DELETE FROM keptSong")
            }
        } catch {
            log.error("The kept songs could not be removed")
        }
    }

    /// Maps one database row to a kept-song row.
    ///
    /// - Parameter row: The row read from the `keptSong` table.
    /// - Returns: The row, or nil when its stored file cannot be decoded.
    static func keptSongRow(_ row: Row) -> KeptSongRow? {
        let encoded: String = row["file"]
        guard let data = encoded.data(using: .utf8),
              let file = try? JSONDecoder().decode(StoredFile.self, from: data)
        else { return nil }
        return KeptSongRow(
            songID: row["songID"],
            fileName: row["fileName"],
            byteCount: row["byteCount"],
            isTranscode: row["isTranscode"],
            file: file,
            lastPlayedAt: row["lastPlayedAt"],
            isDownload: row["isDownload"],
            isOutdated: row["isOutdated"]
        )
    }

    /// Encodes a stored file for the `keptSong` table.
    ///
    /// - Parameter file: The stored file.
    /// - Returns: The JSON text, or nil when encoding fails.
    static func encodeStoredFile(_ file: StoredFile) -> String? {
        guard let data = try? JSONEncoder().encode(file) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Decodes a stored file from its JSON text.
    ///
    /// - Parameter text: The JSON text from the database.
    /// - Returns: The stored file, or nil when decoding fails.
    static func decodeStoredFile(_ text: String) -> StoredFile? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(StoredFile.self, from: data)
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
        closeDatabases()
        try? FileManager.default.removeItem(at: accountDirectory)
    }

    /// Closes the database without removing the account's folder, for switching to another account.
    ///
    /// Every later read or write does nothing, and the next store on the same folder reads the same data.
    package func close() {
        guard lifecycle.markClosed() else { return }
        closeDatabases()
    }

    /// Closes the pool or queue, once closed for the store.
    private func closeDatabases() {
        if let pool {
            try? pool.close()
        } else if let queue {
            try? queue.close()
        }
    }

    // MARK: - Observations

    /// Builds an AsyncStream from a ValueObservation over the database.
    ///
    /// Equal consecutive values are dropped, so a write that does not change
    /// what a screen shows does not redraw it.
    func observe<Value: Equatable & Sendable>(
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
                var last: Value?
                var hasLast = false
                do {
                    for try await value in observation.values(in: writer) {
                        if hasLast, last == value { continue }
                        last = value
                        hasLast = true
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
        let wasRecreated: Bool
        let isInMemory: Bool
    }

    /// Opens the database, recreating it once when it is damaged, and falling
    /// back to an in-memory database when even that fails.
    ///
    /// A database that another connection holds locked is never replaced: the store keeps the file
    /// and runs on an in-memory database for this run instead.
    private static func open(directory: URL, log: HSLog) -> Opened {
        let fileURL = directory.appendingPathComponent(fileName)
        switch attemptOpen(fileURL: fileURL, directory: directory) {
        case .opened(let pool):
            return Opened(writer: pool, pool: pool, queue: nil, wasRecreated: false, isInMemory: false)
        case .busy:
            log.error("Library database is locked; using memory for this run")
            return openInMemory(wasRecreated: false)
        case .failed:
            break
        }
        log.error("Library database could not be opened; recreating it")
        removeDatabaseFiles(at: fileURL)
        switch attemptOpen(fileURL: fileURL, directory: directory) {
        case .opened(let pool):
            return Opened(writer: pool, pool: pool, queue: nil, wasRecreated: true, isInMemory: false)
        case .busy:
            log.error("Library database is locked; using memory for this run")
            return openInMemory(wasRecreated: false)
        case .failed:
            break
        }
        log.error("Library database could not be recreated; using memory")
        return openInMemory(wasRecreated: true)
    }

    /// What one try at opening the database file did.
    private enum OpenAttempt {
        /// The pool opened and migrated.
        case opened(DatabasePool)
        /// Another connection held the file locked.
        case busy
        /// Opening or migrating failed for another reason.
        case failed
    }

    /// Opens an in-memory database and migrates it.
    ///
    /// - Parameter wasRecreated: Whether the database file was damaged and replaced.
    /// - Returns: The opened store on a memory database.
    private static func openInMemory(wasRecreated: Bool) -> Opened {
        do {
            let queue = try DatabaseQueue()
            try migrate(queue)
            return Opened(writer: queue, pool: nil, queue: queue, wasRecreated: wasRecreated, isInMemory: true)
        } catch {
            let queue = try! DatabaseQueue()
            return Opened(writer: queue, pool: nil, queue: queue, wasRecreated: wasRecreated, isInMemory: true)
        }
    }

    /// Prepares the account folder, opens the pool and migrates it.
    ///
    /// The pool waits up to five seconds for another connection to release its write lock.
    ///
    /// - Returns: The opened pool, or why opening or migrating failed.
    private static func attemptOpen(fileURL: URL, directory: URL) -> OpenAttempt {
        do {
            try prepareDirectory(directory)
            var configuration = Configuration()
            configuration.busyMode = .timeout(5)
            let pool = try DatabasePool(path: fileURL.path, configuration: configuration)
            do {
                try migrate(pool)
            } catch {
                try? pool.close()
                return Self.isBusy(error) ? .busy : .failed
            }
            protectFiles(at: fileURL)
            return .opened(pool)
        } catch {
            return Self.isBusy(error) ? .busy : .failed
        }
    }

    /// Whether an error is SQLite's "database is locked".
    ///
    /// - Parameter error: The error opening or migrating threw.
    /// - Returns: True for `SQLITE_BUSY` and its extended codes.
    private static func isBusy(_ error: any Error) -> Bool {
        guard let databaseError = error as? DatabaseError else { return false }
        return databaseError.resultCode == .SQLITE_BUSY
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

    /// Removes the database file and its SQLite sidecar files, leaving other files in the account folder.
    private static func removeDatabaseFiles(at fileURL: URL) {
        let fileManager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fileManager.removeItem(atPath: fileURL.path + suffix)
        }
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
        migrator.registerMigration("v2") { db in
            try db.execute(sql: "ALTER TABLE song ADD COLUMN liked INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "ALTER TABLE song ADD COLUMN disliked INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "ALTER TABLE song ADD COLUMN rating INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "ALTER TABLE playlist ADD COLUMN covers TEXT NOT NULL DEFAULT '[]'")
            try db.execute(sql: "ALTER TABLE playlist ADD COLUMN generatedBy TEXT")
            try db.execute(sql: "ALTER TABLE playlist ADD COLUMN expiresAt INTEGER")
            try db.execute(sql: "ALTER TABLE recentItem ADD COLUMN covers TEXT NOT NULL DEFAULT '[]'")
            try db.execute(sql: "ALTER TABLE recentItem ADD COLUMN songCount INTEGER")
            try db.execute(sql: "ALTER TABLE recentItem ADD COLUMN edition TEXT")
            try db.execute(sql: "ALTER TABLE recentItem ADD COLUMN year INTEGER")
            try db.execute(sql: """
                CREATE TABLE page (
                    key TEXT PRIMARY KEY NOT NULL,
                    value TEXT NOT NULL,
                    storedAt INTEGER NOT NULL
                )
                """)
        }
        migrator.registerMigration("v3") { db in
            try db.execute(sql: """
                CREATE TABLE keptSong (
                    songID TEXT PRIMARY KEY NOT NULL,
                    fileName TEXT NOT NULL,
                    byteCount INTEGER NOT NULL,
                    isTranscode INTEGER NOT NULL,
                    file TEXT NOT NULL,
                    lastPlayedAt INTEGER NOT NULL
                )
                """)
        }
        migrator.registerMigration("v4") { db in
            try db.execute(sql: """
                CREATE TABLE entityStatus (
                    id TEXT PRIMARY KEY NOT NULL,
                    liked INTEGER NOT NULL DEFAULT 0,
                    disliked INTEGER NOT NULL DEFAULT 0,
                    rating INTEGER NOT NULL DEFAULT 0,
                    inLibrary INTEGER
                )
                """)
            try Self.fillEntityStatuses(db)
        }
        migrator.registerMigration("v5") { db in
            try db.execute(sql: "ALTER TABLE playlist ADD COLUMN owner TEXT NOT NULL DEFAULT ''")
            try db.execute(sql: "ALTER TABLE playlist ADD COLUMN isPublic INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "ALTER TABLE playlist ADD COLUMN isTemporary INTEGER NOT NULL DEFAULT 0")
        }
        migrator.registerMigration("v6") { db in
            try db.execute(sql: "ALTER TABLE keptSong ADD COLUMN isDownload INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "ALTER TABLE keptSong ADD COLUMN isOutdated INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: """
                CREATE TABLE downloadSource (
                    key TEXT PRIMARY KEY NOT NULL,
                    addedAt INTEGER NOT NULL,
                    checkedAt INTEGER
                )
                """)
            try db.execute(sql: """
                CREATE TABLE downloadSourceSong (
                    key TEXT NOT NULL REFERENCES downloadSource(key) ON DELETE CASCADE,
                    position INTEGER NOT NULL,
                    songID TEXT NOT NULL,
                    PRIMARY KEY (key, position)
                )
                """)
            try db.execute(sql: "CREATE INDEX downloadSourceSong_song ON downloadSourceSong(songID)")
            try db.execute(sql: """
                CREATE TABLE downloadAttempt (
                    songID TEXT PRIMARY KEY NOT NULL,
                    fileName TEXT NOT NULL,
                    file TEXT NOT NULL,
                    isTranscode INTEGER NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0,
                    failure TEXT
                )
                """)
        }
        migrator.registerMigration("v7") { db in
            try db.execute(sql: """
                CREATE TABLE pendingChange (
                    entityID TEXT NOT NULL,
                    aspect TEXT NOT NULL,
                    value TEXT NOT NULL,
                    previous TEXT,
                    changedAt INTEGER NOT NULL,
                    isSent INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (entityID, aspect)
                )
                """)
            try db.execute(sql: """
                CREATE TABLE pendingPick (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    source TEXT NOT NULL
                )
                """)
        }
        try migrator.migrate(writer)
        try writer.write { db in
            try db.execute(sql: "DELETE FROM pendingChange WHERE isSent = 1")
        }
    }

    // MARK: - Row helpers

    /// Maps one entity status row.
    ///
    /// - Parameter row: A row carrying `liked`, `disliked`, `rating` and `inLibrary`.
    /// - Returns: The status the row holds.
    private static func status(from row: Row) -> EntityStatus {
        EntityStatus(
            feedback: Feedback(
                isLiked: row["liked"] as Bool,
                isDisliked: row["disliked"] as Bool,
                rating: row["rating"] as Int
            ),
            inLibrary: row["inLibrary"] as Bool?
        )
    }

    /// Fills the status table from the library lists and entity pages already
    /// stored, so card menus are right before the first refresh.
    ///
    /// A page that no longer decodes is skipped; the next refresh reads it again.
    ///
    /// - Parameter db: The database to fill.
    private static func fillEntityStatuses(_ db: Database) throws {
        try db.execute(sql: "INSERT INTO entityStatus (id, inLibrary) SELECT id, 1 FROM album")
        try db.execute(sql: "INSERT INTO entityStatus (id, inLibrary) SELECT id, 1 FROM artist")
        let pages = try Row.fetchCursor(
            db,
            sql: "SELECT key, value FROM page WHERE key LIKE 'album:%' OR key LIKE 'artist:%'"
        )
        let decoder = JSONDecoder()
        while let row = try pages.next() {
            let key: String = row["key"]
            let value: String = row["value"]
            let data = Data(value.utf8)
            if key.hasPrefix("album:"), let page = try? decoder.decode(AlbumDetail.self, from: data) {
                let status = EntityStatus(feedback: page.feedback, inLibrary: page.inLibrary)
                try writeEntityStatus(db, id: page.id, status: status)
            } else if let page = try? decoder.decode(ArtistDetail.self, from: data) {
                let status = EntityStatus(feedback: page.feedback, inLibrary: page.inLibrary)
                try writeEntityStatus(db, id: page.id, status: status)
            }
        }
    }

    /// Reads every stored album and artist status.
    ///
    /// - Parameter db: The database to read.
    /// - Returns: The statuses by entity id.
    private static func fetchEntityStatuses(_ db: Database) throws -> [String: EntityStatus] {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT id, liked, disliked, rating, inLibrary FROM entityStatus"
        )
        var result: [String: EntityStatus] = [:]
        result.reserveCapacity(rows.count)
        for row in rows {
            let id: String = row["id"]
            result[id] = status(from: row)
        }
        return result
    }

    /// Reads one stored album or artist status.
    ///
    /// - Parameters:
    ///   - db: The database to read.
    ///   - id: The entity's client id.
    /// - Returns: The stored status, or nil when no status is stored.
    private static func fetchEntityStatus(_ db: Database, id: String) throws -> EntityStatus? {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT liked, disliked, rating, inLibrary FROM entityStatus WHERE id = ?",
            arguments: [id]
        ) else { return nil }
        return status(from: row)
    }

    /// Writes one album or artist status, replacing any stored status for the id.
    ///
    /// - Parameters:
    ///   - db: The database to write.
    ///   - id: The entity's client id.
    ///   - status: The status to store.
    private static func writeEntityStatus(_ db: Database, id: String, status: EntityStatus) throws {
        try db.execute(
            sql: """
                INSERT INTO entityStatus (id, liked, disliked, rating, inLibrary)
                VALUES (:id, :liked, :disliked, :rating, :inLibrary)
                ON CONFLICT(id) DO UPDATE SET
                    liked = excluded.liked,
                    disliked = excluded.disliked,
                    rating = excluded.rating,
                    inLibrary = excluded.inLibrary
                """,
            arguments: [
                "id": id,
                "liked": status.feedback.isLiked,
                "disliked": status.feedback.isDisliked,
                "rating": status.feedback.rating,
                "inLibrary": status.inLibrary,
            ]
        )
    }

    /// Applies one optimistic change to an album's or artist's stored status.
    ///
    /// - Parameters:
    ///   - db: The database to write.
    ///   - change: The change to apply.
    private static func applyEntityStatus(_ db: Database, change: EntityChange) throws {
        let existing = try fetchEntityStatus(db, id: change.id)
        let base = existing ?? EntityStatus()
        let updated = EntityStatus(
            feedback: change.feedback ?? base.feedback,
            inLibrary: change.inLibrary ?? base.inLibrary
        )
        if existing == updated { return }
        try writeEntityStatus(db, id: change.id, status: updated)
    }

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

    /// Returns the cached upsert statement for songs.
    ///
    /// - Parameters:
    ///   - db: The database running the write.
    ///   - keepsDetails: Whether the conflict update leaves the stored explicit
    ///     flag alone; library membership is always written.
    /// - Returns: The statement ready for binding.
    static func upsertStatement(_ db: Database, keepsDetails: Bool) throws -> Statement {
        let details = keepsDetails ? "" : ",\n                isExplicit = excluded.isExplicit"
        return try db.cachedStatement(sql: """
            INSERT INTO song
                (id, title, artists, albumID, albumTitle, duration, availability, inLibrary,
                 isExplicit, hasImage, liked, disliked, rating)
            VALUES
                (:id, :title, :artists, :albumID, :albumTitle, :duration, :availability, :inLibrary,
                 :isExplicit, :hasImage, :liked, :disliked, :rating)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                artists = excluded.artists,
                albumID = excluded.albumID,
                albumTitle = excluded.albumTitle,
                duration = excluded.duration,
                availability = excluded.availability,
                hasImage = excluded.hasImage,
                liked = excluded.liked,
                disliked = excluded.disliked,
                rating = excluded.rating,
                inLibrary = excluded.inLibrary\(details)
            """)
    }

    /// Inserts a song or updates the stored copy through a cached statement.
    ///
    /// - Parameters:
    ///   - song: The song to store.
    ///   - statement: The statement from `upsertStatement(_:keepsDetails:)`.
    ///   - encoder: The JSON encoder shared by one store call.
    static func upsertSong(_ song: Song, using statement: Statement, encoder: JSONEncoder) throws {
        let artistsData = try encoder.encode(song.artists)
        try statement.execute(arguments: [
            "id": song.id,
            "title": song.title,
            "artists": String(decoding: artistsData, as: UTF8.self),
            "albumID": song.albumID,
            "albumTitle": song.albumTitle,
            "duration": song.duration,
            "availability": song.availability.rawValue,
            "inLibrary": song.inLibrary,
            "isExplicit": song.isExplicit,
            "hasImage": song.hasImage,
            "liked": song.feedback.isLiked,
            "disliked": song.feedback.isDisliked,
            "rating": song.feedback.rating,
        ])
    }

    /// Deletes the oldest entity pages beyond the 200 newest, with their song
    /// lists, and then any orphan songs.
    private static func pruneEntityPages(_ db: Database) throws {
        let stale = try String.fetchAll(
            db,
            sql: """
                SELECT key FROM page
                WHERE (key LIKE 'album:%' OR key LIKE 'artist:%')
                  AND key NOT IN (SELECT key FROM downloadSource)
                ORDER BY storedAt DESC, rowid DESC
                LIMIT -1 OFFSET 200
                """
        )
        guard !stale.isEmpty else { return }
        for key in stale {
            try db.execute(sql: "DELETE FROM page WHERE key = ?", arguments: [key])
            if key.hasPrefix("album:") {
                try db.execute(sql: "DELETE FROM collection WHERE key = ?", arguments: [key])
            } else if key.hasPrefix("artist:") {
                let id = String(key.dropFirst("artist:".count))
                try db.execute(
                    sql: "DELETE FROM collection WHERE key IN (?, ?)",
                    arguments: ["artist-top:\(id)", "artist-preview:\(id)"]
                )
            }
        }
        try deleteOrphanSongs(db)
    }

    /// Updates one stored page's value and timestamp.
    ///
    /// - Parameters:
    ///   - db: The database running the write.
    ///   - key: The page's key.
    ///   - value: The new value.
    private static func updatePage<V: Encodable>(_ db: Database, key: String, value: V) throws {
        let data = try JSONEncoder().encode(value)
        try db.execute(
            sql: "UPDATE page SET value = ?, storedAt = ? WHERE key = ?",
            arguments: [String(decoding: data, as: UTF8.self), milliseconds(Date()), key]
        )
    }

    /// Deletes songs no song list or download source refers to any more.
    static func deleteOrphanSongs(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM song WHERE NOT EXISTS (
                SELECT 1 FROM collectionSong WHERE collectionSong.songID = song.id
            ) AND NOT EXISTS (
                SELECT 1 FROM downloadSourceSong WHERE downloadSourceSong.songID = song.id
            )
            """)
    }

    /// Reads the playlist list.
    private static func fetchPlaylists(_ db: Database) throws -> [Playlist] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT id, name, songCount, duration, changed, covers, generatedBy, expiresAt,
                       owner, isPublic, isTemporary
                FROM playlist ORDER BY position
                """
        ).map { row in
            let coversJSON: String = row["covers"]
            let covers = (try? JSONDecoder().decode([String].self, from: Data(coversJSON.utf8))) ?? []
            let generatedBy: String? = row["generatedBy"]
            let expiresMS: Int64? = row["expiresAt"]
            return Playlist(
                id: row["id"],
                name: row["name"],
                songCount: row["songCount"],
                duration: row["duration"],
                changed: row["changed"],
                covers: covers,
                generatedBy: generatedBy,
                expiresAt: expiresMS.map { Date(timeIntervalSince1970: Double($0) / 1000) },
                owner: row["owner"],
                isPublic: row["isPublic"],
                isTemporary: row["isTemporary"]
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
            sql: """
                SELECT kind, itemID, title, subtitle, playedAt, covers, songCount, edition, year
                FROM recentItem ORDER BY position
                """
        ).compactMap { row in
            let rawKind: String = row["kind"]
            guard let kind = RecentItem.Kind(rawValue: rawKind) else { return nil }
            let coversJSON: String = row["covers"]
            let covers = (try? JSONDecoder().decode([String].self, from: Data(coversJSON.utf8))) ?? []
            let songCount: Int? = row["songCount"]
            let edition: String? = row["edition"]
            let year: Int? = row["year"]
            return RecentItem(
                kind: kind,
                itemID: row["itemID"],
                title: row["title"],
                subtitle: row["subtitle"],
                playedAt: Date(timeIntervalSince1970: Double(row["playedAt"] as Int64) / 1000),
                covers: covers,
                songCount: songCount,
                edition: edition,
                year: year
            )
        }
    }

    /// Reads one song list in list order.
    private static func fetchSongs(_ db: Database, key: String) throws -> [Song] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT song.id, song.title, song.artists, song.albumID, song.albumTitle, song.duration,
                       song.availability, song.inLibrary, song.isExplicit, song.hasImage,
                       song.liked, song.disliked, song.rating
                FROM collectionSong
                JOIN song ON song.id = collectionSong.songID
                WHERE collectionSong.collectionKey = ?
                ORDER BY collectionSong.position
                """,
            arguments: [key]
        )
        let decoder = JSONDecoder()
        return rows.map { Self.song(from: $0, decoder: decoder) }
    }

    /// Reads every wanted downloaded song once, by title.
    private static func fetchDownloadedSongs(_ db: Database) throws -> [Song] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT DISTINCT song.id, song.title, song.artists, song.albumID, song.albumTitle, song.duration,
                       song.availability, song.inLibrary, song.isExplicit, song.hasImage,
                       song.liked, song.disliked, song.rating
                FROM downloadSourceSong
                JOIN song ON song.id = downloadSourceSong.songID
                ORDER BY song.title COLLATE NOCASE, song.id
                """
        )
        let decoder = JSONDecoder()
        return rows.map { Self.song(from: $0, decoder: decoder) }
    }

    /// Maps one song row to the song model.
    private static func song(from row: Row, decoder: JSONDecoder) -> Song {
        let artistsJSON: String = row["artists"]
        let artists = (try? decoder.decode(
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
            hasImage: row["hasImage"],
            feedback: Feedback(
                isLiked: row["liked"],
                isDisliked: row["disliked"],
                rating: row["rating"]
            )
        )
    }

    /// Converts a date to unix milliseconds.
    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}

/// A thread-safe closed flag so a store stops touching a closed database.
final class Lifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    /// Whether the store was closed by `close()` or `erase()`.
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

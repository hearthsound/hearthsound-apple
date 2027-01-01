// SPDX-License-Identifier: MPL-2.0
// DownloadRows: the library store's download sources, attempts and observations.
import Foundation
import GRDB
import HSModel
import HSTransport

/// One download source and the song ids it holds, in list order.
package struct DownloadSourceRow: Equatable, Sendable {
    /// The source's stored key.
    package let key: String
    /// When the source was added, in unix milliseconds.
    package let addedAt: Int64
    /// When the song list was last checked with the server, in unix milliseconds.
    package let checkedAt: Int64?
    /// The song ids the source wants, in list order.
    package let songIDs: [String]

    /// Creates a download source row.
    package init(key: String, addedAt: Int64, checkedAt: Int64?, songIDs: [String]) {
        self.key = key
        self.addedAt = addedAt
        self.checkedAt = checkedAt
        self.songIDs = songIDs
    }

    /// The parsed source, or nil when the key is not one this version knows.
    package var source: DownloadSource? {
        DownloadSource(key: key)
    }
}

/// The download state the store reports: sources, finished song ids and unfinished attempts.
package struct DownloadSnapshot: Equatable, Sendable {
    /// Every download source, oldest first.
    package let sources: [DownloadSourceRow]
    /// The ids of songs whose download file is stored.
    package let done: Set<String>
    /// The unfinished download attempts.
    package let attempts: [DownloadAttempt]

    /// Creates a download snapshot.
    package init(sources: [DownloadSourceRow], done: Set<String>, attempts: [DownloadAttempt]) {
        self.sources = sources
        self.done = done
        self.attempts = attempts
    }
}

/// The row a finished download replaced, when there was one.
package struct ReplacedKeptFile: Equatable, Sendable {
    /// The replaced row's file name in the songs folder.
    package let fileName: String
    /// Whether the replaced row was itself a download.
    package let wasDownload: Bool

    /// Creates a replaced-file description.
    package init(fileName: String, wasDownload: Bool) {
        self.fileName = fileName
        self.wasDownload = wasDownload
    }
}

extension LibraryStore {
    /// Throws when the store was closed by sign-out.
    private func requireOpen() throws {
        if lifecycle.isClosed { throw HSError.cancelled }
    }

    /// Every download source with its song ids, oldest first.
    ///
    /// - Returns: The source rows.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func downloadSources() throws -> [DownloadSourceRow] {
        try requireOpen()
        return try writer.read { db in
            try Self.fetchDownloadSources(db)
        }
    }

    /// Stores a new source with a complete song list and marks it checked now.
    ///
    /// - Parameters:
    ///   - key: The source's key.
    ///   - songs: The songs the source wants, in order.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func saveDownloadSource(key: String, songs: [Song]) async throws {
        try requireOpen()
        try await writer.write { db in
            let encoder = JSONEncoder()
            let upsert = try Self.upsertStatement(db, keepsDetails: true)
            for song in songs {
                try Self.upsertSong(song, using: upsert, encoder: encoder)
            }
            let now = Self.milliseconds(Date())
            try db.execute(
                sql: """
                    INSERT INTO downloadSource (key, addedAt, checkedAt) VALUES (?, ?, ?)
                    ON CONFLICT(key) DO UPDATE SET checkedAt = excluded.checkedAt
                    """,
                arguments: [key, now, now]
            )
            try Self.replaceSourceSongs(db, key: key, songIDs: songs.map(\.id))
        }
    }

    /// Adds one song to a source, storing its row and skipping it when the source already holds it.
    ///
    /// - Parameters:
    ///   - key: The source's key.
    ///   - song: The song to add.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func addDownloadSong(key: String, song: Song) async throws {
        try requireOpen()
        try await writer.write { db in
            let encoder = JSONEncoder()
            let upsert = try Self.upsertStatement(db, keepsDetails: true)
            try Self.upsertSong(song, using: upsert, encoder: encoder)
            try db.execute(
                sql: """
                    INSERT INTO downloadSource (key, addedAt, checkedAt) VALUES (?, ?, NULL)
                    ON CONFLICT(key) DO NOTHING
                    """,
                arguments: [key, Self.milliseconds(Date())]
            )
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM downloadSourceSong WHERE key = ? AND songID = ?",
                arguments: [key, song.id]
            ) ?? 0
            guard exists == 0 else { return }
            let position = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(position), -1) + 1 FROM downloadSourceSong WHERE key = ?",
                arguments: [key]
            ) ?? 0
            try db.execute(
                sql: "INSERT INTO downloadSourceSong (key, position, songID) VALUES (?, ?, ?)",
                arguments: [key, position, song.id]
            )
        }
    }

    /// Replaces the song ids of a source that already exists and marks it checked now.
    ///
    /// A source that was removed meanwhile is not created again.
    ///
    /// - Parameters:
    ///   - key: The source's key.
    ///   - songIDs: The song ids to want, in order.
    ///   - checkedAt: When the list was last checked with the server, or nil.
    /// - Returns: True when the source existed and was updated, false when it was gone.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    @discardableResult
    package func setDownloadSongs(key: String, songIDs: [String], checkedAt: Int64?) async throws -> Bool {
        try requireOpen()
        return try await writer.write { db in
            try db.execute(
                sql: "UPDATE downloadSource SET checkedAt = ? WHERE key = ?",
                arguments: [checkedAt, key]
            )
            guard db.changesCount > 0 else { return false }
            try Self.replaceSourceSongs(db, key: key, songIDs: songIDs)
            return true
        }
    }

    /// Removes every download source and its song list, for Remove All Downloads.
    ///
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func removeAllDownloadSources() async throws {
        try requireOpen()
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM downloadSourceSong")
            try db.execute(sql: "DELETE FROM downloadSource")
        }
    }

    /// Removes one source and its song list.
    ///
    /// - Parameter key: The source's key.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func removeDownloadSource(key: String) async throws {
        try requireOpen()
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM downloadSourceSong WHERE key = ?", arguments: [key])
            try db.execute(sql: "DELETE FROM downloadSource WHERE key = ?", arguments: [key])
        }
    }

    /// Every finished download row.
    ///
    /// - Returns: The rows, oldest first.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func downloads() throws -> [KeptSongRow] {
        try requireOpen()
        return try writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT songID, fileName, byteCount, isTranscode, file, lastPlayedAt, isDownload, isOutdated
                    FROM keptSong WHERE isDownload = 1 ORDER BY lastPlayedAt, songID
                    """
            ).compactMap(Self.keptSongRow)
        }
    }

    /// Every unfinished download attempt.
    ///
    /// - Returns: The attempts.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func attempts() throws -> [DownloadAttempt] {
        try requireOpen()
        return try writer.read { db in
            try Self.fetchAttempts(db)
        }
    }

    /// One unfinished download attempt.
    ///
    /// - Parameter songID: The song's client id.
    /// - Returns: The attempt, or nil when there is none.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func attempt(songID: String) throws -> DownloadAttempt? {
        try requireOpen()
        return try writer.read { db in
            try Self.fetchAttempts(db).first { $0.songID == songID }
        }
    }

    /// Saves or replaces one download attempt.
    ///
    /// - Parameter attempt: The attempt to save.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func saveAttempt(_ attempt: DownloadAttempt) async throws {
        try requireOpen()
        guard let file = Self.encodeStoredFile(attempt.file) else {
            throw HSError.decoding
        }
        try await writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO downloadAttempt (songID, fileName, file, isTranscode, attempts, failure)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(songID) DO UPDATE SET
                        fileName = excluded.fileName,
                        file = excluded.file,
                        isTranscode = excluded.isTranscode,
                        attempts = excluded.attempts,
                        failure = excluded.failure
                    """,
                arguments: [
                    attempt.songID,
                    attempt.fileName,
                    file,
                    attempt.isTranscode,
                    attempt.attempts,
                    attempt.failure?.stored,
                ]
            )
        }
    }

    /// Saves a recovered finished download in one transaction: its song, its source entry and its attempt.
    ///
    /// - Parameters:
    ///   - key: The source's key, usually the downloaded-songs source.
    ///   - song: The song the file belongs to.
    ///   - attempt: The attempt describing the file already on disk.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func saveRecoveredDownload(key: String, song: Song, attempt: DownloadAttempt) async throws {
        try requireOpen()
        guard let file = Self.encodeStoredFile(attempt.file) else {
            throw HSError.decoding
        }
        try await writer.write { db in
            let encoder = JSONEncoder()
            let upsert = try Self.upsertStatement(db, keepsDetails: true)
            try Self.upsertSong(song, using: upsert, encoder: encoder)
            try db.execute(
                sql: """
                    INSERT INTO downloadSource (key, addedAt, checkedAt) VALUES (?, ?, NULL)
                    ON CONFLICT(key) DO NOTHING
                    """,
                arguments: [key, Self.milliseconds(Date())]
            )
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM downloadSourceSong WHERE key = ? AND songID = ?",
                arguments: [key, song.id]
            ) ?? 0
            if exists == 0 {
                let position = try Int.fetchOne(
                    db,
                    sql: "SELECT COALESCE(MAX(position), -1) + 1 FROM downloadSourceSong WHERE key = ?",
                    arguments: [key]
                ) ?? 0
                try db.execute(
                    sql: "INSERT INTO downloadSourceSong (key, position, songID) VALUES (?, ?, ?)",
                    arguments: [key, position, song.id]
                )
            }
            try db.execute(
                sql: """
                    INSERT INTO downloadAttempt (songID, fileName, file, isTranscode, attempts, failure)
                    VALUES (?, ?, ?, ?, ?, NULL)
                    ON CONFLICT(songID) DO UPDATE SET
                        fileName = excluded.fileName,
                        file = excluded.file,
                        isTranscode = excluded.isTranscode,
                        attempts = excluded.attempts,
                        failure = NULL
                    """,
                arguments: [
                    attempt.songID,
                    attempt.fileName,
                    file,
                    attempt.isTranscode,
                    attempt.attempts,
                ]
            )
        }
    }

    /// Removes one download attempt.
    ///
    /// - Parameter songID: The song's client id.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func removeAttempt(songID: String) async throws {
        try requireOpen()
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM downloadAttempt WHERE songID = ?", arguments: [songID])
        }
    }

    /// Turns an attempt into a finished download row in one transaction.
    ///
    /// - Parameters:
    ///   - songID: The song's client id.
    ///   - byteCount: The downloaded file's size in bytes.
    /// - Returns: The replaced row, or nil when there was none or no attempt.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func finishAttempt(songID: String, byteCount: Int64) async throws -> ReplacedKeptFile? {
        try requireOpen()
        return try await writer.write { db in
            guard let attempt = try Row.fetchOne(
                db,
                sql: "SELECT fileName, file, isTranscode FROM downloadAttempt WHERE songID = ?",
                arguments: [songID]
            ) else { return nil }
            let replaced = try Row.fetchOne(
                db,
                sql: "SELECT fileName, isDownload FROM keptSong WHERE songID = ?",
                arguments: [songID]
            ).map { ReplacedKeptFile(fileName: $0["fileName"], wasDownload: $0["isDownload"]) }
            try db.execute(
                sql: """
                    INSERT INTO keptSong
                        (songID, fileName, byteCount, isTranscode, file, lastPlayedAt, isDownload, isOutdated)
                    VALUES (?, ?, ?, ?, ?, ?, 1, 0)
                    ON CONFLICT(songID) DO UPDATE SET
                        fileName = excluded.fileName,
                        byteCount = excluded.byteCount,
                        isTranscode = excluded.isTranscode,
                        file = excluded.file,
                        lastPlayedAt = excluded.lastPlayedAt,
                        isDownload = 1,
                        isOutdated = 0
                    """,
                arguments: [
                    songID,
                    attempt["fileName"],
                    byteCount,
                    attempt["isTranscode"],
                    attempt["file"],
                    Self.milliseconds(Date()),
                ]
            )
            try db.execute(sql: "DELETE FROM downloadAttempt WHERE songID = ?", arguments: [songID])
            return replaced
        }
    }

    /// How much space the downloads use.
    ///
    /// - Returns: The total size in bytes.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func downloadBytes() throws -> Int64 {
        try requireOpen()
        return try writer.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT COALESCE(SUM(byteCount), 0) FROM keptSong WHERE isDownload = 1"
            ) ?? 0
        }
    }

    /// Observes the ids of every song with a file on the phone, download or kept.
    ///
    /// - Returns: A stream that yields the song ids whenever they change.
    package func songIDsOnPhone() -> AsyncStream<Set<String>> {
        observe { db in
            Set(try String.fetchAll(db, sql: "SELECT songID FROM keptSong"))
        }
    }

    /// Observes the download sources, finished downloads and attempts.
    ///
    /// - Returns: A stream that yields the state whenever it changes.
    package func downloadState() -> AsyncStream<DownloadSnapshot> {
        observe { db in
            try DownloadSnapshot(
                sources: try Self.fetchDownloadSources(db),
                done: Set(try String.fetchAll(
                    db,
                    sql: "SELECT songID FROM keptSong WHERE isDownload = 1 AND isOutdated = 0"
                )),
                attempts: try Self.fetchAttempts(db)
            )
        }
    }

    /// Reads the stored titles of the given albums.
    ///
    /// - Parameter ids: The album ids.
    /// - Returns: The titles by album id, for the albums whose page is stored.
    package func albumTitles(ids: [String]) -> [String: String] {
        guard !lifecycle.isClosed, !ids.isEmpty else { return [:] }
        let keys = ids.map { PageKey.album($0).rawValue }
        let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ", ")
        let raws: [String]
        do {
            raws = try writer.read { db in
                try String.fetchAll(
                    db,
                    sql: "SELECT value FROM page WHERE key IN (\(placeholders))",
                    arguments: StatementArguments(keys)
                )
            }
        } catch {
            return [:]
        }
        let decoder = JSONDecoder()
        var titles: [String: String] = [:]
        for raw in raws {
            guard let detail = try? decoder.decode(AlbumDetail.self, from: Data(raw.utf8)) else { continue }
            titles[detail.id] = detail.title
        }
        return titles
    }

    /// Replaces the song ids of one source.
    private static func replaceSourceSongs(_ db: Database, key: String, songIDs: [String]) throws {
        try db.execute(sql: "DELETE FROM downloadSourceSong WHERE key = ?", arguments: [key])
        let insert = try db.cachedStatement(sql: """
            INSERT INTO downloadSourceSong (key, position, songID) VALUES (?, ?, ?)
            """)
        for (position, songID) in songIDs.enumerated() {
            try insert.execute(arguments: [key, position, songID])
        }
    }

    /// Reads every download source with its song ids.
    private static func fetchDownloadSources(_ db: Database) throws -> [DownloadSourceRow] {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT key, addedAt, checkedAt FROM downloadSource ORDER BY addedAt, key"
        )
        var songsByKey: [String: [String]] = [:]
        for row in try Row.fetchAll(
            db,
            sql: "SELECT key, songID FROM downloadSourceSong ORDER BY key, position"
        ) {
            let key: String = row["key"]
            songsByKey[key, default: []].append(row["songID"])
        }
        return rows.map { row in
            let key: String = row["key"]
            return DownloadSourceRow(
                key: key,
                addedAt: row["addedAt"],
                checkedAt: row["checkedAt"],
                songIDs: songsByKey[key] ?? []
            )
        }
    }

    /// Reads every unfinished attempt.
    private static func fetchAttempts(_ db: Database) throws -> [DownloadAttempt] {
        try Row.fetchAll(
            db,
            sql: "SELECT songID, fileName, file, isTranscode, attempts, failure FROM downloadAttempt ORDER BY songID"
        ).compactMap { row in
            let encoded: String = row["file"]
            guard let file = decodeStoredFile(encoded) else { return nil }
            let failureText: String? = row["failure"]
            return DownloadAttempt(
                songID: row["songID"],
                fileName: row["fileName"],
                file: file,
                isTranscode: row["isTranscode"],
                attempts: row["attempts"],
                failure: failureText.flatMap(DownloadFailure.init(stored:))
            )
        }
    }
}

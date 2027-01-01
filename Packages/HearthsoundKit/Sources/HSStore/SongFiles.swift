// SPDX-License-Identifier: MPL-2.0
// SongFiles: songs kept on the phone for playing again, and downloads that stay until removed.
import Foundation
import HSModel
import HSTransport

/// A song kept on the phone for playing again without the server, or downloaded for offline use.
package struct KeptSong: Sendable, Equatable {
    /// The song's client id.
    package let songID: String
    /// The kept file's name in its folder.
    package let fileName: String
    /// The kept file's size in bytes.
    package let byteCount: Int64
    /// Whether the kept file is a transcode rather than the stored file.
    package let isTranscode: Bool
    /// The stored file the song had when it was kept, for the quality label and the server check.
    package let file: StoredFile
    /// The kept file's location.
    package let url: URL

    /// Creates a kept song.
    ///
    /// - Parameters:
    ///   - songID: The song's client id.
    ///   - fileName: The file's name in its folder.
    ///   - byteCount: The kept file's size in bytes.
    ///   - isTranscode: Whether the kept file is a transcode.
    ///   - file: The stored file the song had when it was kept.
    ///   - url: The kept file's location.
    package init(
        songID: String,
        fileName: String,
        byteCount: Int64,
        isTranscode: Bool,
        file: StoredFile,
        url: URL
    ) {
        self.songID = songID
        self.fileName = fileName
        self.byteCount = byteCount
        self.isTranscode = isTranscode
        self.file = file
        self.url = url
    }
}

/// Owns the audio files kept on the phone for one account.
///
/// Two folders belong to this actor. Kept copies for playing again live at
/// `<caches>/accounts/<accountID>/songs/` under a 2 GB limit and are hard links of
/// the media cache's files. Downloads live at `<support>/accounts/<accountID>/downloads/`,
/// stay until the listener removes them, and are never evicted by the kept-songs limit.
/// Rows for both live in the library store's `keptSong` table.
package actor SongFiles {
    /// The setting key holding the kept-songs limit in bytes.
    package static let limitKey = "songCacheLimit"
    /// The limit before the listener chooses one: 2 GB.
    package static let defaultLimit: Int64 = 2_000_000_000
    /// The limits offered in the account settings, in bytes; zero is Off.
    package static let limits: [Int64] = [
        0,
        500_000_000,
        1_000_000_000,
        2_000_000_000,
        5_000_000_000,
        10_000_000_000,
        20_000_000_000,
    ]

    /// The songs folder holding kept copies for playing again.
    package nonisolated let directory: URL
    /// The downloads folder holding files the listener asked to keep.
    package nonisolated let downloadsDirectory: URL

    private let library: LibraryStore
    private let now: @Sendable () -> Date
    private var prepared = false
    private var reconciled = false

    /// Creates the file owner for one account.
    ///
    /// - Parameters:
    ///   - accountID: The account's id.
    ///   - cachesDirectory: The caches directory to place the songs folder under.
    ///   - supportDirectory: The support directory to place the downloads folder under.
    ///   - library: The library store holding the kept-song rows and the limit.
    ///   - now: The wall clock for last-played times.
    package init(
        accountID: String,
        cachesDirectory: URL,
        supportDirectory: URL,
        library: LibraryStore,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let account = { (root: URL, name: String) in
            root
                .appendingPathComponent("accounts", isDirectory: true)
                .appendingPathComponent(accountID, isDirectory: true)
                .appendingPathComponent(name, isDirectory: true)
        }
        directory = account(cachesDirectory, "songs")
        downloadsDirectory = account(supportDirectory, "downloads")
        self.library = library
        self.now = now
    }

    /// Creates the folders and drops files without a row and rows without a file.
    package func prepare() async {
        prepareDirectory()
        await reconcileIfNeeded()
    }

    /// Creates the folders once.
    private func prepareDirectory() {
        guard !prepared else { return }
        prepared = true
        try? ProtectedDirectory.create(directory)
        try? ProtectedDirectory.create(downloadsDirectory)
    }

    /// The file location of a kept-song row.
    private func url(for row: KeptSongRow) -> URL {
        (row.isDownload ? downloadsDirectory : directory).appendingPathComponent(row.fileName)
    }

    /// One song kept on the phone, whether a download or a kept copy.
    ///
    /// A kept copy counts as played now. A row whose file is gone is removed.
    ///
    /// - Parameter songID: The song's client id.
    /// - Returns: The kept song, or nil when it is not on the phone.
    package func kept(songID: String) async -> KeptSong? {
        await reconcileIfNeeded()
        guard let row = library.keptSong(songID: songID) else { return nil }
        let url = url(for: row)
        guard FileManager.default.fileExists(atPath: url.path) else {
            await library.removeKeptSong(songID: songID)
            return nil
        }
        if !row.isDownload {
            await library.saveKeptSong(KeptSongRow(
                songID: row.songID,
                fileName: row.fileName,
                byteCount: row.byteCount,
                isTranscode: row.isTranscode,
                file: row.file,
                lastPlayedAt: Self.milliseconds(now()),
                isDownload: row.isDownload,
                isOutdated: row.isOutdated
            ))
        }
        return KeptSong(
            songID: row.songID,
            fileName: row.fileName,
            byteCount: row.byteCount,
            isTranscode: row.isTranscode,
            file: row.file,
            url: url
        )
    }

    /// Records a file already hard-linked into the songs folder, and removes the longest unplayed until the limit holds.
    ///
    /// A file larger than the limit, or any file while the limit is Off, is removed instead.
    /// When the song is downloaded, the linked file is removed and the download is left alone.
    ///
    /// - Parameters:
    ///   - linkedFile: The file's location in the songs folder.
    ///   - songID: The song's client id.
    ///   - file: The stored file the source was built from.
    ///   - isTranscode: Whether the kept file is a transcode.
    package func keep(linkedFile: URL, songID: String, file: StoredFile, isTranscode: Bool = false) async {
        prepareDirectory()
        if let existing = library.keptSong(songID: songID), existing.isDownload {
            try? FileManager.default.removeItem(at: linkedFile)
            return
        }
        let limit = currentLimit()
        let size = Self.fileSize(linkedFile)
        guard limit > 0, size > 0, size <= limit else {
            try? FileManager.default.removeItem(at: linkedFile)
            return
        }
        if let previous = library.keptSong(songID: songID), previous.fileName != linkedFile.lastPathComponent {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(previous.fileName))
        }
        await library.saveKeptSong(KeptSongRow(
            songID: songID,
            fileName: linkedFile.lastPathComponent,
            byteCount: size,
            isTranscode: isTranscode,
            file: file,
            lastPlayedAt: Self.milliseconds(now())
        ))
        await enforceLimit()
    }

    /// Removes a kept file that can no longer be used, deleting its row and its file.
    ///
    /// Used when a download or kept copy cannot be decoded, or its file is gone. When a file
    /// name is given, only a row that still names that file is removed, so a download that
    /// replaced it in the meantime survives.
    ///
    /// - Parameters:
    ///   - songID: The song's client id.
    ///   - fileName: The file the caller found unusable, or nil for whatever row the song has.
    package func unreadable(songID: String, fileName: String? = nil) async {
        prepareDirectory()
        guard let row = library.keptSong(songID: songID) else { return }
        if let fileName, row.fileName != fileName { return }
        try? FileManager.default.removeItem(at: url(for: row))
        await library.removeKeptSong(songID: songID)
    }

    /// Marks a file as out of date because the server has a new one.
    ///
    /// A kept copy is removed and its file deleted. A download keeps playing its
    /// old file until a new one replaces it, and is only marked out of date.
    ///
    /// - Parameter songID: The song's client id.
    /// - Returns: True when the song was a download and was marked out of date.
    @discardableResult
    package func outdated(songID: String) async -> Bool {
        prepareDirectory()
        guard let row = library.keptSong(songID: songID) else { return false }
        if row.isDownload {
            await library.saveKeptSong(KeptSongRow(
                songID: row.songID,
                fileName: row.fileName,
                byteCount: row.byteCount,
                isTranscode: row.isTranscode,
                file: row.file,
                lastPlayedAt: row.lastPlayedAt,
                isDownload: true,
                isOutdated: true
            ))
            return true
        }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(row.fileName))
        await library.removeKeptSong(songID: songID)
        return false
    }

    /// Turns a kept copy that matches a download attempt into a finished download.
    ///
    /// - Parameters:
    ///   - songID: The song's client id.
    ///   - attempt: The download attempt waiting for the file.
    /// - Returns: True when the kept copy matched and became the download.
    /// - Throws: A database error from finishing the attempt.
    package func adoptKept(songID: String, as attempt: DownloadAttempt) async throws -> Bool {
        prepareDirectory()
        guard let row = library.keptSong(songID: songID), !row.isDownload else { return false }
        let matches: Bool
        if attempt.isTranscode {
            matches = row.isTranscode && row.file.size == attempt.file.size
                && row.file.suffix == attempt.file.suffix && row.byteCount > 0
        } else {
            matches = !row.isTranscode && row.byteCount == attempt.file.size && row.file.suffix == attempt.file.suffix
        }
        guard matches else { return false }
        let source = directory.appendingPathComponent(row.fileName)
        let destination = downloadsDirectory.appendingPathComponent(attempt.fileName)
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            return false
        }
        try await library.saveAttempt(attempt)
        _ = try await library.finishAttempt(songID: songID, byteCount: row.byteCount)
        return true
    }

    /// Finishes a download attempt from the file already in the downloads folder.
    ///
    /// Deletes the file of any row the download replaced.
    ///
    /// - Parameter songID: The song's client id.
    /// - Throws: A database error, or `HSError.cancelled` when the store is closed.
    package func finish(songID: String) async throws {
        prepareDirectory()
        guard let attempt = try library.attempt(songID: songID) else { return }
        let fileURL = downloadsDirectory.appendingPathComponent(attempt.fileName)
        let byteCount = Self.fileSize(fileURL)
        guard let replaced = try await library.finishAttempt(songID: songID, byteCount: byteCount) else { return }
        let oldFolder = replaced.wasDownload ? downloadsDirectory : directory
        let oldURL = oldFolder.appendingPathComponent(replaced.fileName)
        if oldURL != fileURL {
            try? FileManager.default.removeItem(at: oldURL)
        }
    }

    /// Removes a download: its row, its attempt and its file.
    ///
    /// A kept copy of the same song is not touched.
    ///
    /// - Parameter songID: The song's client id.
    /// - Throws: A database error, or `HSError.cancelled` when the store is closed.
    package func removeDownload(songID: String) async throws {
        prepareDirectory()
        if let row = library.keptSong(songID: songID), row.isDownload {
            try? FileManager.default.removeItem(at: downloadsDirectory.appendingPathComponent(row.fileName))
            await library.removeKeptSong(songID: songID)
        }
        if let attempt = try library.attempt(songID: songID) {
            try? FileManager.default.removeItem(at: downloadsDirectory.appendingPathComponent(attempt.fileName))
            try await library.removeAttempt(songID: songID)
        }
    }

    /// How much space the downloads use.
    ///
    /// - Returns: The total size in bytes.
    /// - Throws: A database error, or `HSError.cancelled` when the store is closed.
    package nonisolated func downloadBytes() throws -> Int64 {
        try library.downloadBytes()
    }

    /// Changes the kept-songs limit and removes the longest unplayed until the folder fits.
    ///
    /// Downloads are never evicted.
    ///
    /// - Parameter limit: The new limit in bytes; zero is Off.
    package func setLimit(_ limit: Int64) async {
        await reconcileIfNeeded()
        await library.setSetting(max(0, limit), key: Self.limitKey)
        await enforceLimit()
    }

    /// The kept-songs limit in bytes; zero is Off.
    ///
    /// - Returns: The stored limit, or the default when none was chosen.
    package func currentLimit() -> Int64 {
        max(0, library.setting(Int64.self, key: Self.limitKey) ?? Self.defaultLimit)
    }

    /// How much space the kept copies for playing again use.
    ///
    /// - Returns: The total size in bytes; downloads are not counted.
    package func usedBytes() async -> Int64 {
        await reconcileIfNeeded()
        return library.keptSongs()
            .filter { !$0.isDownload }
            .reduce(0) { $0 + max(0, $1.byteCount) }
    }

    /// Removes every kept song and download, their rows and both folders, for sign-out.
    package func removeAll() async {
        prepared = true
        await library.removeAllKeptSongs()
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: downloadsDirectory)
    }

    /// Removes the longest unplayed kept copies until the folder fits the limit.
    private func enforceLimit() async {
        let limit = currentLimit()
        var used = library.keptSongs()
            .filter { !$0.isDownload }
            .reduce(Int64(0)) { $0 + max(0, $1.byteCount) }
        for row in library.keptSongs() where !row.isDownload && used > limit {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(row.fileName))
            await library.removeKeptSong(songID: row.songID)
            used -= max(0, row.byteCount)
        }
    }

    /// Drops files without a row and rows without a file once, after the folders exist.
    ///
    /// Only the songs folder is cleaned; the downloads folder is left alone.
    private func reconcileIfNeeded() async {
        prepareDirectory()
        guard !reconciled else { return }
        reconciled = true
        // A database that runs in memory (locked, or recreated) does not know the kept files: keep them.
        guard !library.isInMemory else { return }
        let fileManager = FileManager.default
        var keptNames = Set<String>()
        for row in library.keptSongs() {
            if fileManager.fileExists(atPath: url(for: row).path) {
                if !row.isDownload {
                    keptNames.insert(row.fileName)
                }
            } else {
                await library.removeKeptSong(songID: row.songID)
            }
        }
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where !keptNames.contains(name) {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// The size of a file in bytes.
    ///
    /// - Parameter url: The file.
    /// - Returns: The size, or zero when the file cannot be read.
    private static func fileSize(_ url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber
        else { return 0 }
        return size.int64Value
    }

    /// A date in milliseconds since the reference time.
    ///
    /// - Parameter date: The date.
    /// - Returns: The milliseconds.
    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSinceReferenceDate * 1000).rounded())
    }
}

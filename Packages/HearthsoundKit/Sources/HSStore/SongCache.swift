// SPDX-License-Identifier: MPL-2.0
// SongCache: songs played before, kept on the phone up to a limit the listener sets.
import Foundation
import HSModel

/// A song kept on the phone for playing again without the server.
package struct KeptSong: Sendable, Equatable {
    /// The song's client id.
    package let songID: String
    /// The kept file's name in the songs folder.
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
    ///   - fileName: The file's name in the songs folder.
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

/// The songs played before, kept in a per-account folder up to a size limit.
///
/// The folder lives at `<caches>/accounts/<accountID>/songs/`. Kept files are hard links of the
/// media cache's files, so keeping one copies no byte. Rows live in the library store and are
/// ordered by when their song was last played; the longest unplayed are removed when the folder
/// would pass the limit.
package actor SongCache {
    /// The setting key holding the limit in bytes.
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

    /// The songs folder.
    package nonisolated let directory: URL

    private let library: LibraryStore
    private let now: @Sendable () -> Date
    private var prepared = false
    private var reconciled = false

    /// Creates the cache for one account.
    ///
    /// - Parameters:
    ///   - accountID: The account's id.
    ///   - cachesDirectory: The caches directory to place the songs folder under.
    ///   - library: The library store holding the kept-song rows and the limit.
    ///   - now: The wall clock for last-played times.
    package init(
        accountID: String,
        cachesDirectory: URL,
        library: LibraryStore,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        directory = cachesDirectory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(accountID, isDirectory: true)
            .appendingPathComponent("songs", isDirectory: true)
        self.library = library
        self.now = now
    }

    /// Creates the songs folder and drops files without a row and rows without a file.
    package func prepare() async {
        prepareDirectory()
        await reconcileIfNeeded()
    }

    /// Creates the songs folder once.
    private func prepareDirectory() {
        guard !prepared else { return }
        prepared = true
        try? ProtectedDirectory.create(directory)
    }

    /// One song kept on the phone.
    ///
    /// The song counts as played now. A row whose file is gone is removed.
    ///
    /// - Parameter songID: The song's client id.
    /// - Returns: The kept song, or nil when it is not kept.
    package func kept(songID: String) async -> KeptSong? {
        await reconcileIfNeeded()
        guard let row = library.keptSong(songID: songID) else { return nil }
        let url = directory.appendingPathComponent(row.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            await library.removeKeptSong(songID: songID)
            return nil
        }
        let playedAt = Self.milliseconds(now())
        await library.saveKeptSong(KeptSongRow(
            songID: row.songID,
            fileName: row.fileName,
            byteCount: row.byteCount,
            isTranscode: row.isTranscode,
            file: row.file,
            lastPlayedAt: playedAt
        ))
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
    ///
    /// - Parameters:
    ///   - linkedFile: The file's location in the songs folder.
    ///   - songID: The song's client id.
    ///   - file: The stored file the source was built from.
    ///   - isTranscode: Whether the kept file is a transcode.
    package func keep(linkedFile: URL, songID: String, file: StoredFile, isTranscode: Bool = false) async {
        prepareDirectory()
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

    /// Removes a kept song and its file.
    ///
    /// - Parameter songID: The song's client id.
    package func remove(songID: String) async {
        prepareDirectory()
        guard let row = library.keptSong(songID: songID) else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(row.fileName))
        await library.removeKeptSong(songID: songID)
    }

    /// Changes the limit and removes the longest unplayed until the folder fits.
    ///
    /// - Parameter limit: The new limit in bytes; zero is Off.
    package func setLimit(_ limit: Int64) async {
        await reconcileIfNeeded()
        await library.setSetting(max(0, limit), key: Self.limitKey)
        await enforceLimit()
    }

    /// The limit in bytes; zero is Off.
    ///
    /// - Returns: The stored limit, or the default when none was chosen.
    package func currentLimit() -> Int64 {
        max(0, library.setting(Int64.self, key: Self.limitKey) ?? Self.defaultLimit)
    }

    /// How much space the kept songs use.
    ///
    /// - Returns: The total size in bytes.
    package func usedBytes() async -> Int64 {
        await reconcileIfNeeded()
        return library.keptSongs().reduce(0) { $0 + max(0, $1.byteCount) }
    }

    /// Removes every kept song, their rows and the songs folder, for sign-out.
    package func removeAll() async {
        prepared = true
        await library.removeAllKeptSongs()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Removes the longest unplayed kept songs until the folder fits the limit.
    private func enforceLimit() async {
        let limit = currentLimit()
        var used = library.keptSongs().reduce(Int64(0)) { $0 + max(0, $1.byteCount) }
        for row in library.keptSongs() where used > limit {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(row.fileName))
            await library.removeKeptSong(songID: row.songID)
            used -= max(0, row.byteCount)
        }
    }

    /// Drops files without a row and rows without a file once, after the songs folder exists.
    private func reconcileIfNeeded() async {
        prepareDirectory()
        guard !reconciled else { return }
        reconciled = true
        let fileManager = FileManager.default
        var keptNames = Set<String>()
        for row in library.keptSongs() {
            if fileManager.fileExists(atPath: directory.appendingPathComponent(row.fileName).path) {
                keptNames.insert(row.fileName)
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

    /// A date in milliseconds since the reference date.
    ///
    /// - Parameter date: The date.
    /// - Returns: The milliseconds.
    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSinceReferenceDate * 1000).rounded())
    }
}

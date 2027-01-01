// SPDX-License-Identifier: MPL-2.0
// SongFilesTests: kept songs, their limit, eviction order, missing files and clearing.
import Foundation
import GRDB
import HSModel
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// Creates a fresh temporary caches directory for a test.
private func makeCachesDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("hs-song-cache-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A thread-safe clock for the eviction-order tests.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    /// Creates a clock at a date.
    ///
    /// - Parameter date: The starting date.
    init(_ date: Date) {
        self.date = date
    }

    /// The current date.
    func get() -> Date {
        lock.withLock { date }
    }

    /// Moves the clock.
    ///
    /// - Parameter newDate: The new date.
    func set(_ newDate: Date) {
        lock.withLock { date = newDate }
    }
}

/// A quiet log for tests.
private func quietLog() -> HSLog {
    HSLog { _, _ in }
}

/// Waits for a semaphore signal, off the async context.
private func waitOnLockSemaphore(_ semaphore: DispatchSemaphore) {
    semaphore.wait()
}

/// A stored file as the server reports it.
private func storedFile(
    suffix: String = "flac",
    contentType: String = "audio/flac",
    size: Int64 = 400
) -> StoredFile {
    StoredFile(
        contentType: contentType,
        suffix: suffix,
        size: size,
        duration: 180,
        quality: Quality(format: "flac", bitrateKbps: 900, sampleRate: 44_100, bitDepth: 16, lossless: true)
    )
}

/// Writes a file of the given size into the songs folder and records it as kept.
///
/// - Parameters:
///   - bytes: The file size.
///   - cache: The songs folder's cache.
///   - songID: The song's client id.
///   - file: The stored file the source was built from.
///   - isTranscode: Whether the kept file is a transcode.
/// - Returns: The kept file's URL.
@discardableResult
private func keep(
    _ bytes: Int,
    in cache: SongFiles,
    songID: String,
    file: StoredFile = storedFile(),
    isTranscode: Bool = false
) async throws -> URL {
    try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
    let url = cache.directory.appendingPathComponent(UUID().uuidString.lowercased())
    try Data(count: bytes).write(to: url)
    await cache.keep(linkedFile: url, songID: songID, file: file, isTranscode: isTranscode)
    return url
}

@Suite("SongFiles")
struct SongFilesTests {
    /// Keeping a song makes it available at once, with its file, size, kind and stored file.
    @Test func keepAndKeptRoundTrip() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let cache = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let file = storedFile(suffix: "wv", contentType: "audio/wavpack", size: 900)
        let url = try await keep(500, in: cache, songID: "tr_1", file: file, isTranscode: true)

        let kept = try #require(await cache.kept(songID: "tr_1"))
        #expect(kept.songID == "tr_1")
        #expect(kept.url == url)
        #expect(kept.byteCount == 500)
        #expect(kept.isTranscode)
        #expect(kept.file == file)
        #expect(await cache.usedBytes() == 500)
        #expect(await cache.currentLimit() == SongFiles.defaultLimit)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    /// Off keeps nothing and removes what was kept.
    @Test func offKeepsNothing() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let cache = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let kept = try await keep(400, in: cache, songID: "tr_1")
        await cache.setLimit(0)

        #expect(await cache.kept(songID: "tr_1") == nil)
        #expect(!FileManager.default.fileExists(atPath: kept.path))
        let rejected = try await keep(100, in: cache, songID: "tr_2")
        #expect(await cache.kept(songID: "tr_2") == nil)
        #expect(!FileManager.default.fileExists(atPath: rejected.path))
        #expect(await cache.usedBytes() == 0)
    }

    /// A file larger than the limit is not kept.
    @Test func fileLargerThanTheLimitIsNotKept() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let cache = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        await cache.setLimit(1000)

        let big = try await keep(1200, in: cache, songID: "tr_big")
        #expect(await cache.kept(songID: "tr_big") == nil)
        #expect(!FileManager.default.fileExists(atPath: big.path))
    }

    /// The longest unplayed song leaves when another one would pass the limit.
    @Test func longestUnplayedIsRemovedFirst() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 1000))
        let cache = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library, now: { clock.get() })
        await cache.setLimit(1000)

        try await keep(400, in: cache, songID: "tr_a")
        clock.set(Date(timeIntervalSinceReferenceDate: 2000))
        let b = try await keep(400, in: cache, songID: "tr_b")
        clock.set(Date(timeIntervalSinceReferenceDate: 3000))
        _ = try await keep(400, in: cache, songID: "tr_c")

        #expect(await cache.kept(songID: "tr_a") == nil, "the oldest song was not the one removed")
        #expect(await cache.kept(songID: "tr_b") != nil)
        #expect(await cache.kept(songID: "tr_c") != nil)

        // Playing b makes c the longest unplayed.
        clock.set(Date(timeIntervalSinceReferenceDate: 4000))
        _ = await cache.kept(songID: "tr_b")
        _ = try await keep(400, in: cache, songID: "tr_d")
        #expect(await cache.kept(songID: "tr_c") == nil)
        #expect(await cache.kept(songID: "tr_b") != nil)
        #expect(await cache.kept(songID: "tr_d") != nil)
        #expect(FileManager.default.fileExists(atPath: b.path))
    }

    /// Lowering the limit removes the longest unplayed until the folder fits.
    @Test func loweredLimitRemovesUntilItFits() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 1000))
        let cache = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library, now: { clock.get() })
        await cache.setLimit(1000)
        try await keep(400, in: cache, songID: "tr_a")
        clock.set(Date(timeIntervalSinceReferenceDate: 2000))
        try await keep(400, in: cache, songID: "tr_b")

        await cache.setLimit(500)
        #expect(await cache.kept(songID: "tr_a") == nil)
        #expect(await cache.kept(songID: "tr_b") != nil)
        #expect(await cache.usedBytes() == 400)
        #expect(await cache.currentLimit() == 500)
    }

    /// A kept row whose file is gone is reported as not kept and removed.
    @Test func missingFileIsRemovedOnLookup() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let cache = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let url = try await keep(400, in: cache, songID: "tr_1")
        try FileManager.default.removeItem(at: url)

        #expect(await cache.kept(songID: "tr_1") == nil)
        #expect(library.keptSong(songID: "tr_1") == nil)
        #expect(await cache.usedBytes() == 0)
    }

    /// Opening the cache removes rows without a file and files without a row.
    @Test func openingDropsOrphans() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let first = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let kept = try await keep(400, in: first, songID: "tr_1")
        let missing = try await keep(400, in: first, songID: "tr_2")
        let orphan = first.directory.appendingPathComponent(UUID().uuidString.lowercased())
        try Data(count: 10).write(to: orphan)
        try FileManager.default.removeItem(at: missing)

        let second = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        #expect(await second.usedBytes() == 400)
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path), "a file without a row was left behind")
        #expect(library.keptSong(songID: "tr_2") == nil)
        #expect(library.keptSong(songID: "tr_1") != nil)
    }

    /// A database that runs in memory does not know the kept rows, so opening the cache leaves its files alone.
    @Test func lockedDatabaseKeepsKeptFiles() async throws {
        let caches = try makeCachesDirectory()
        let accountDirectory = caches
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent("acct", isDirectory: true)
        try FileManager.default.createDirectory(at: accountDirectory, withIntermediateDirectories: true)
        let fileURL = accountDirectory.appendingPathComponent("library.sqlite")
        let locked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let locker = Thread {
            do {
                let queue = try DatabaseQueue(path: fileURL.path)
                try queue.writeWithoutTransaction { db in
                    try db.execute(sql: "BEGIN EXCLUSIVE")
                    locked.signal()
                    release.wait()
                    try db.execute(sql: "ROLLBACK")
                }
            } catch {
                locked.signal()
            }
        }
        locker.start()
        waitOnLockSemaphore(locked)
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let cache = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let keptFile = cache.directory.appendingPathComponent("kept-file.flac")
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        try Data(count: 400).write(to: keptFile)
        await cache.prepare()
        let exists = FileManager.default.fileExists(atPath: keptFile.path)
        library.close()
        release.signal()
        #expect(exists, "the kept file was deleted although the database ran in memory")
    }

    /// Keeping a newer copy of a song replaces the older file and row.
    @Test func keepingAgainReplacesTheOlderCopy() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let cache = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let older = try await keep(300, in: cache, songID: "tr_1")
        let newer = try await keep(600, in: cache, songID: "tr_1")

        #expect(!FileManager.default.fileExists(atPath: older.path))
        #expect(FileManager.default.fileExists(atPath: newer.path))
        #expect(await cache.kept(songID: "tr_1")?.byteCount == 600)
        #expect(await cache.usedBytes() == 600)
    }

    /// Removing one song deletes its file and row; removing all deletes the folder.
    @Test func removeAndRemoveAll() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let cache = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let first = try await keep(300, in: cache, songID: "tr_1")
        let second = try await keep(300, in: cache, songID: "tr_2")

        await cache.unreadable(songID: "tr_1")
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: second.path))
        #expect(await cache.usedBytes() == 300)

        await cache.removeAll()
        #expect(!FileManager.default.fileExists(atPath: cache.directory.path))
        #expect(library.keptSongs().isEmpty)
        #expect(await cache.usedBytes() == 0)
    }

    /// The limit starts at 2 GB and is remembered across caches of the same account.
    @Test func limitIsRemembered() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let first = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        #expect(await first.currentLimit() == 2_000_000_000)
        await first.setLimit(5_000_000_000)

        let second = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        #expect(await second.currentLimit() == 5_000_000_000)
    }

    /// Downloads are never evicted by the kept-songs limit and do not count as kept bytes.
    @Test func downloadsAreNotEvicted() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let files = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        await files.setLimit(1000)
        let download = try await download(1800, in: files, library: library, songID: "tr_big")
        _ = try await keep(400, in: files, songID: "tr_kept")

        #expect(FileManager.default.fileExists(atPath: download.path))
        #expect(await files.kept(songID: "tr_big")?.url == download)
        #expect(await files.usedBytes() == 400)
        #expect(try files.downloadBytes() == 1800)

        // Lowering the limit drops the kept copy but keeps the download.
        await files.setLimit(100)
        #expect(await files.kept(songID: "tr_kept") == nil)
        #expect(await files.kept(songID: "tr_big") != nil)
        #expect(try files.downloadBytes() == 1800)
    }

    /// Finishing a new download for the same song replaces the row and deletes the old file.
    @Test func finishSwapsAndDeletes() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let files = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let first = try await download(300, in: files, library: library, songID: "tr_1", fileName: "tr_1-300.flac")
        let second = try await download(500, in: files, library: library, songID: "tr_1", fileName: "tr_1-500.flac")

        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: second.path))
        let row = try #require(try library.downloads().first)
        #expect(row.fileName == "tr_1-500.flac")
        #expect(row.byteCount == 500)
        #expect(try library.attempts().isEmpty)
    }

    /// Keeping a song that is downloaded discards the linked copy and leaves the download alone.
    @Test func keepIgnoredForDownload() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let files = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let download = try await download(300, in: files, library: library, songID: "tr_1")

        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        let linked = files.directory.appendingPathComponent("kept.flac")
        try Data(count: 300).write(to: linked)
        await files.keep(linkedFile: linked, songID: "tr_1", file: storedFile(size: 300))

        #expect(!FileManager.default.fileExists(atPath: linked.path))
        #expect(FileManager.default.fileExists(atPath: download.path))
        let row = try #require(library.keptSong(songID: "tr_1"))
        #expect(row.isDownload)
        #expect(await files.usedBytes() == 0)
        #expect(try files.downloadBytes() == 300)
    }

    /// A kept copy of the same file and size becomes the download without another transfer.
    @Test func adoptKeptMovesIntoDownloads() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let files = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let file = storedFile(size: 400)
        let keptURL = try await keep(400, in: files, songID: "tr_1", file: file)
        let matching = DownloadAttempt(
            songID: "tr_1",
            fileName: "tr_1-400.flac",
            file: file,
            isTranscode: false
        )
        #expect(try await files.adoptKept(songID: "tr_1", as: matching))

        let moved = files.downloadsDirectory.appendingPathComponent("tr_1-400.flac")
        #expect(!FileManager.default.fileExists(atPath: keptURL.path))
        #expect(FileManager.default.fileExists(atPath: moved.path))
        #expect(await files.kept(songID: "tr_1")?.url == moved)
        let row = try #require(library.keptSong(songID: "tr_1"))
        #expect(row.isDownload)
        #expect(try library.attempts().isEmpty)

        // A different size is not adopted and stays kept.
        let other = try await keep(300, in: files, songID: "tr_2", file: file)
        let mismatch = DownloadAttempt(
            songID: "tr_2",
            fileName: "tr_2-400.flac",
            file: file,
            isTranscode: false
        )
        #expect(try await files.adoptKept(songID: "tr_2", as: mismatch) == false)
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(library.keptSong(songID: "tr_2")?.isDownload == false)
    }

    /// Marking a download out of date keeps its file; marking a kept copy removes it.
    @Test func outdatedKeepsDownloads() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let files = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let download = try await download(300, in: files, library: library, songID: "tr_1")
        let kept = try await keep(300, in: files, songID: "tr_2")

        #expect(await files.outdated(songID: "tr_1"))
        #expect(FileManager.default.fileExists(atPath: download.path))
        #expect(library.keptSong(songID: "tr_1")?.isOutdated == true)

        #expect(await files.outdated(songID: "tr_2") == false)
        #expect(!FileManager.default.fileExists(atPath: kept.path))
        #expect(library.keptSong(songID: "tr_2") == nil)
    }

    /// Removing a download deletes its row, attempt and file, and leaves a kept copy alone.
    @Test func removeDownload() async throws {
        let caches = try makeCachesDirectory()
        let library = LibraryStore(accountID: "acct", supportDirectory: caches, log: quietLog())
        let files = SongFiles(accountID: "acct", cachesDirectory: caches, supportDirectory: caches, library: library)
        let download = try await download(300, in: files, library: library, songID: "tr_1", fileName: "tr_1-300.flac")

        try FileManager.default.createDirectory(at: files.downloadsDirectory, withIntermediateDirectories: true)
        let partial = files.downloadsDirectory.appendingPathComponent("tr_2-400.flac")
        try Data(count: 100).write(to: partial)
        try await library.saveAttempt(DownloadAttempt(
            songID: "tr_2",
            fileName: "tr_2-400.flac",
            file: storedFile(),
            isTranscode: false
        ))
        let kept = try await keep(300, in: files, songID: "tr_3")

        try await files.removeDownload(songID: "tr_1")
        try await files.removeDownload(songID: "tr_2")
        #expect(!FileManager.default.fileExists(atPath: download.path))
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(try library.downloads().isEmpty)
        #expect(try library.attempts().isEmpty)
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(try files.downloadBytes() == 0)
    }
}

/// Writes a file into the downloads folder, saves an attempt and finishes it.
///
/// - Parameters:
///   - bytes: The file size.
///   - files: The file owner.
///   - library: The library store.
///   - songID: The song's client id.
///   - file: The stored file the download was built from.
///   - fileName: The file name in the downloads folder.
/// - Returns: The downloaded file's URL.
private func download(
    _ bytes: Int,
    in files: SongFiles,
    library: LibraryStore,
    songID: String,
    file: StoredFile = storedFile(),
    fileName: String? = nil
) async throws -> URL {
    let name = fileName ?? "\(songID)-\(bytes).flac"
    try FileManager.default.createDirectory(at: files.downloadsDirectory, withIntermediateDirectories: true)
    let url = files.downloadsDirectory.appendingPathComponent(name)
    try Data(count: bytes).write(to: url)
    try await library.saveAttempt(DownloadAttempt(
        songID: songID,
        fileName: name,
        file: file,
        isTranscode: false
    ))
    try await files.finish(songID: songID)
    return url
}

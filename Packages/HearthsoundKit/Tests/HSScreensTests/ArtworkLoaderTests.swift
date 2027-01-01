// SPDX-License-Identifier: MPL-2.0
// ArtworkLoaderTests: disk freshness, stale fallbacks, the missing-image
// memory and removal.
import Foundation
import HSModel
import HSScreens
import HSTestSupport
import Testing

/// Creates a fresh temporary images directory.
private func makeImagesDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("hs-artwork-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite("ArtworkLoader")
struct ArtworkLoaderTests {
    /// A file under 24 hours old answers without a fetch.
    @Test func diskHitWithinOneDaySkipsFetch() async throws {
        let directory = try makeImagesDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("al_1-300")
        let bytes = Data("cover".utf8)
        try bytes.write(to: file)

        let fetches = Locked(0)
        let loader = ArtworkLoader(
            fetch: { _, _ in
                fetches.update { $0 += 1 }
                return Data("fresh".utf8)
            },
            directory: directory
        )
        let loaded = await loader.image(for: "al_1", size: 300)
        #expect(loaded == bytes)
        #expect(fetches.get() == 0)
    }

    /// An older file is replaced when the server answers.
    @Test func staleFileIsReplacedWhenFetchSucceeds() async throws {
        let directory = try makeImagesDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("al_1-300")
        try Data("old".utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -48 * 60 * 60)],
            ofItemAtPath: file.path
        )

        let loader = ArtworkLoader(fetch: { _, _ in Data("fresh".utf8) }, directory: directory)
        let loaded = await loader.image(for: "al_1", size: 300)
        #expect(loaded == Data("fresh".utf8))
        #expect(try Data(contentsOf: file) == Data("fresh".utf8))
    }

    /// An older file is served when the fetch fails, and ignored when the
    /// server answers that there is no image.
    @Test func staleFileOnFailure() async throws {
        let directory = try makeImagesDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("al_1-300")
        let old = Data("old".utf8)
        try old.write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -48 * 60 * 60)],
            ofItemAtPath: file.path
        )

        let failing = ArtworkLoader(
            fetch: { _, _ in throw HSError.offline },
            directory: directory
        )
        let fallback = await failing.image(for: "al_1", size: 300)
        #expect(fallback == old)

        let missing = ArtworkLoader(fetch: { _, _ in nil }, directory: directory)
        let none = await missing.image(for: "al_1", size: 300)
        #expect(none == nil)
    }

    /// A missing image is remembered for ten minutes, then asked again.
    @Test func missingImageIsRememberedForTenMinutes() async throws {
        let now = Locked(Date(timeIntervalSince1970: 1_800_000_000))
        let fetches = Locked(0)
        let loader = ArtworkLoader(
            fetch: { _, _ in
                fetches.update { $0 += 1 }
                return nil
            },
            directory: nil,
            now: { now.get() }
        )
        let first = await loader.image(for: "al_missing", size: 300)
        #expect(first == nil)
        #expect(fetches.get() == 1)
        let second = await loader.image(for: "al_missing", size: 300)
        #expect(second == nil)
        #expect(fetches.get() == 1)

        now.update { $0 = $0.addingTimeInterval(11 * 60) }
        let third = await loader.image(for: "al_missing", size: 300)
        #expect(third == nil)
        #expect(fetches.get() == 2)
    }

    /// Removing the cache drops memory and disk, and a later request fetches
    /// again.
    @Test func removeAllClearsMemoryAndDisk() async throws {
        let directory = try makeImagesDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fetches = Locked(0)
        let loader = ArtworkLoader(
            fetch: { _, _ in
                fetches.update { $0 += 1 }
                return Data("cover".utf8)
            },
            directory: directory
        )
        let first = await loader.image(for: "al_1", size: 300)
        #expect(first == Data("cover".utf8))
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("al_1-300").path))

        await loader.removeAll()
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        let second = await loader.image(for: "al_1", size: 300)
        #expect(second == Data("cover".utf8))
        #expect(fetches.get() == 2)
    }

    /// A request for a stored cover writes it to the disk cache, and equal
    /// concurrent requests share one fetch.
    @Test func fetchIsSharedAndCachedOnDisk() async throws {
        let directory = try makeImagesDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fetches = Locked(0)
        let loader = ArtworkLoader(
            fetch: { _, _ in
                fetches.update { $0 += 1 }
                try await Task.sleep(for: .milliseconds(30))
                return Data("cover".utf8)
            },
            directory: directory
        )
        async let first = loader.image(for: "al_2", size: 600)
        async let second = loader.image(for: "al_2", size: 600)
        let results = await (first, second)
        #expect(results.0 == Data("cover".utf8))
        #expect(results.1 == Data("cover".utf8))
        #expect(fetches.get() == 1)
        #expect(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("al_2-600").path
        ))
    }

    /// A failed fetch is reported as failed and not remembered as a missing
    /// image, so the next request asks again.
    @Test func failedFetchIsNotRememberedAsMissing() async {
        let fetches = Locked(0)
        let failing = Locked(true)
        let loader = ArtworkLoader(
            fetch: { _, _ in
                fetches.update { $0 += 1 }
                if failing.get() { throw HSError.offline }
                return Data("cover".utf8)
            },
            directory: nil
        )
        let first = await loader.load(for: "al_1", size: 300)
        #expect(first == .failed)
        failing.set(false)
        let second = await loader.load(for: "al_1", size: 300)
        #expect(second == .image(Data("cover".utf8)))
        #expect(fetches.get() == 2)
    }
    /// A saved download cover answers when the cache has no copy and the fetch fails.
    @Test func downloadedCoverAnswersWhenFetchFails() async throws {
        let cache = try makeImagesDirectory()
        let downloads = try makeImagesDirectory()
        defer {
            try? FileManager.default.removeItem(at: cache)
            try? FileManager.default.removeItem(at: downloads)
        }
        let bytes = Data("saved".utf8)
        let saved = downloads.appendingPathComponent("al_1-600")
        try bytes.write(to: saved)

        let loader = ArtworkLoader(
            fetch: { _, _ in throw HSError.offline },
            directory: cache,
            downloads: downloads
        )
        #expect(await loader.image(for: "al_1", size: 96) == bytes)
        await loader.removeDownloads(except: [])
        #expect(!FileManager.default.fileExists(atPath: saved.path))
    }

    /// Saving a download cover stores the 600 pixel image for later offline use.
    @Test func saveForDownloadStoresTheCover() async throws {
        let cache = try makeImagesDirectory()
        let downloads = try makeImagesDirectory()
        defer {
            try? FileManager.default.removeItem(at: cache)
            try? FileManager.default.removeItem(at: downloads)
        }
        let bytes = Data("cover".utf8)
        let loader = ArtworkLoader(
            fetch: { _, _ in bytes },
            directory: cache,
            downloads: downloads
        )
        await loader.saveForDownload(id: "al_1")
        #expect(try Data(contentsOf: downloads.appendingPathComponent("al_1-600")) == bytes)
    }

}

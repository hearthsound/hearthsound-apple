// SPDX-License-Identifier: MPL-2.0
// ArtworkLoader: fetches and caches entity images in memory and on disk, joining equal requests.
import Foundation

/// Fetches artwork bytes at one of three sizes, joining equal requests, keeping
/// the last 100 images in memory and caching downloads on disk.
///
/// A disk copy under 24 hours old answers without a network request. An older
/// copy is read again from the server and replaced, and the old file is served
/// when the fetch fails. A missing image is remembered for 10 minutes.
package actor ArtworkLoader {
    /// The sizes the app asks for.
    package static let allowedSizes = [96, 300, 600]
    /// How long a disk copy is served without asking the server again.
    package static let freshInterval: TimeInterval = 24 * 60 * 60
    /// How long a missing image is remembered in memory.
    package static let missingInterval: TimeInterval = 10 * 60
    /// The most disk space the image cache may use.
    package static let diskLimit: Int64 = 200 * 1024 * 1024

    private struct Key: Hashable {
        let id: String
        let size: Int
    }

    private let fetch: @Sendable (String, Int) async throws -> Data?
    private let directory: URL?
    private let now: @Sendable () -> Date
    private var cache: [Key: Data] = [:]
    private var order: [Key] = []
    private var inFlight: [Key: Task<Data?, Never>] = [:]
    private var missingUntil: [Key: Date] = [:]
    private var preparedDisk = false

    /// Creates a loader over a fetch function and an optional image directory.
    ///
    /// - Parameters:
    ///   - fetch: Fetches the bytes of an image id at a pixel size.
    ///   - directory: The directory holding one cached file per image and size,
    ///     or nil for a memory-only loader.
    ///   - now: The current time, for disk freshness and the missing-image
    ///     memory.
    package init(
        fetch: @escaping @Sendable (String, Int) async throws -> Data?,
        directory: URL? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fetch = fetch
        self.directory = directory
        self.now = now
    }

    /// Returns the image bytes, from memory, the disk cache, the in-flight
    /// request or a fetch.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - size: The requested size; snapped to 96, 300 or 600.
    /// - Returns: The bytes, or nil when there is no image.
    package func image(for id: String, size: Int) async -> Data? {
        let normalized = Self.normalize(size)
        let key = Key(id: id, size: normalized)
        if let data = cache[key] {
            return data
        }
        if let until = missingUntil[key], until > now() {
            return nil
        }
        if let existing = inFlight[key] {
            return await existing.value
        }
        prepareDiskIfNeeded()
        let fetch = self.fetch
        let directory = self.directory
        let now = self.now
        let task = Task<Data?, Never> {
            guard let directory, let file = Self.fileURL(for: key, in: directory) else {
                return (try? await fetch(id, normalized)) ?? nil
            }
            if let data = try? Data(contentsOf: file) {
                let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
                let modified = attributes?[.modificationDate] as? Date ?? .distantPast
                if now().timeIntervalSince(modified) < Self.freshInterval {
                    return data
                }
                return await Self.refresh(
                    id: id,
                    size: normalized,
                    file: file,
                    directory: directory,
                    old: data,
                    fetch: fetch
                )
            }
            guard let fresh = try? await fetch(id, normalized) else { return nil }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fresh.write(to: file, options: .atomic)
            return fresh
        }
        inFlight[key] = task
        let data = await task.value
        inFlight[key] = nil
        if let data {
            missingUntil.removeValue(forKey: key)
            cache[key] = data
            order.removeAll { $0 == key }
            order.append(key)
            while order.count > 100 {
                let oldest = order.removeFirst()
                cache.removeValue(forKey: oldest)
            }
        } else {
            missingUntil[key] = now().addingTimeInterval(Self.missingInterval)
        }
        return data
    }

    /// Drops every cached image in memory and on disk, for sign-out.
    package func removeAll() {
        cache.removeAll()
        order.removeAll()
        missingUntil.removeAll()
        preparedDisk = false
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Drops the oldest disk files once on first use when the cache is over
    /// its limit.
    private func prepareDiskIfNeeded() {
        guard !preparedDisk, let directory else { return }
        preparedDisk = true
        Self.prune(directory: directory)
    }

    /// Fetches a fresh copy to replace an old file, keeping the old file when
    /// the fetch fails.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - size: The normalized pixel size.
    ///   - file: The cached file.
    ///   - directory: The cache directory.
    ///   - old: The old bytes, served when the fetch fails.
    ///   - fetch: The fetch function.
    /// - Returns: The fresh bytes, the old bytes on failure, or nil when the
    ///   server holds no image.
    private static func refresh(
        id: String,
        size: Int,
        file: URL,
        directory: URL,
        old: Data,
        fetch: @escaping @Sendable (String, Int) async throws -> Data?
    ) async -> Data? {
        do {
            guard let fresh = try await fetch(id, size) else { return nil }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fresh.write(to: file, options: .atomic)
            return fresh
        } catch {
            return old
        }
    }

    /// The cached file of one image and size.
    private static func fileURL(for key: Key, in directory: URL) -> URL? {
        let name = "\(key.id)-\(key.size)"
        guard !name.isEmpty, !key.id.contains("/") else { return nil }
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    /// Drops the oldest files until the directory is within the disk limit.
    private static func prune(directory: URL) {
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return }
        var entries: [(url: URL, size: Int64, date: Date)] = urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (
                url,
                Int64(values.fileSize ?? 0),
                values.contentModificationDate ?? .distantPast
            )
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        guard total > diskLimit else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries where total > diskLimit {
            try? fileManager.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    /// Snaps a requested size to one of the allowed sizes.
    static func normalize(_ size: Int) -> Int {
        allowedSizes.min { abs($0 - size) < abs($1 - size) } ?? 300
    }
}

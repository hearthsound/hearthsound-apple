// SPDX-License-Identifier: MPL-2.0
// ArtworkLoader: fetches and caches entity images, joining equal in-flight requests.
import Foundation

/// Fetches artwork bytes at one of three sizes, joining equal requests and
/// keeping the last 100 images in memory.
package actor ArtworkLoader {
    /// The sizes the app asks for.
    package static let allowedSizes = [96, 300, 600]

    private struct Key: Hashable {
        let id: String
        let size: Int
    }

    private let fetch: @Sendable (String, Int) async throws -> Data?
    private var cache: [Key: Data] = [:]
    private var order: [Key] = []
    private var inFlight: [Key: Task<Data?, Never>] = [:]

    /// Creates a loader over a fetch function.
    ///
    /// - Parameter fetch: Fetches the bytes of an image id at a pixel size.
    package init(fetch: @escaping @Sendable (String, Int) async throws -> Data?) {
        self.fetch = fetch
    }

    /// Returns the image bytes, from memory, the in-flight request or a fetch.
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
        if let existing = inFlight[key] {
            return await existing.value
        }
        let fetch = self.fetch
        let task = Task<Data?, Never> {
            (try? await fetch(id, normalized))
        }
        inFlight[key] = task
        let data = await task.value
        inFlight[key] = nil
        if let data {
            cache[key] = data
            order.removeAll { $0 == key }
            order.append(key)
            while order.count > 100 {
                let oldest = order.removeFirst()
                cache.removeValue(forKey: oldest)
            }
        }
        return data
    }

    /// Snaps a requested size to one of the allowed sizes.
    private static func normalize(_ size: Int) -> Int {
        allowedSizes.min { abs($0 - size) < abs($1 - size) } ?? 300
    }
}

// SPDX-License-Identifier: MPL-2.0
// SearchListModel: one search kind's full list, paged by cursor.
import Foundation
import HSModel
import HSNativeAPI
import Observation

/// One search kind's full list for a query, loaded in cursor pages.
///
/// Each page is appended without repeating ids already loaded. A failed page
/// keeps what is loaded; Try Again asks for the same page again.
@MainActor
@Observable
package final class SearchListModel {
    /// How many hits one page asks for.
    package static let pageSize = 60

    /// The kind this list holds.
    package let kind: SearchKind
    /// The query text.
    package let query: String
    /// The loaded songs, for the tracks kind.
    package private(set) var songs: [Song] = []
    /// The loaded albums, for the albums kind.
    package private(set) var albums: [Album] = []
    /// The loaded artists, for the artists kind.
    package private(set) var artists: [Artist] = []
    /// Whether a page is being loaded.
    package private(set) var isLoading = false
    /// Whether every page was loaded.
    package private(set) var isComplete = false
    /// Whether the last page failed; Try Again asks for it again.
    package private(set) var failed = false
    /// Whether the catalog sources did not answer in time.
    package private(set) var incompleteSources = false

    private let loadPage: @MainActor (String?) async throws -> SearchPage
    private var cursor: String?
    private var seen = Set<String>()

    /// Creates a paged list.
    ///
    /// - Parameters:
    ///   - kind: The kind to list.
    ///   - query: The query text.
    ///   - loadPage: Loads one page for a cursor, or the first page for nil.
    package init(
        kind: SearchKind,
        query: String,
        loadPage: @escaping @MainActor (String?) async throws -> SearchPage
    ) {
        self.kind = kind
        self.query = query
        self.loadPage = loadPage
    }

    /// Whether nothing was loaded yet.
    package var isEmpty: Bool {
        songs.isEmpty && albums.isEmpty && artists.isEmpty
    }

    /// Loads the next page unless one is loading, the list is complete or the
    /// last attempt failed.
    package func loadNextIfNeeded() async {
        guard !isLoading, !isComplete, !failed else { return }
        await load()
    }

    /// Asks for the failed page again, keeping what is loaded.
    package func retry() async {
        failed = false
        await load()
    }

    /// Loads one page and appends its unseen items.
    private func load() async {
        guard !isLoading, !isComplete else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await loadPage(cursor)
            if page.incomplete {
                incompleteSources = true
            }
            switch kind {
            case .tracks:
                for song in page.songs where seen.insert(song.id).inserted {
                    songs.append(song)
                }
            case .albums:
                for album in page.albums where seen.insert(album.id).inserted {
                    albums.append(album)
                }
            case .artists:
                for artist in page.artists where seen.insert(artist.id).inserted {
                    artists.append(artist)
                }
            }
            failed = false
            if let next = page.nextCursor, !next.isEmpty {
                cursor = next
            } else {
                isComplete = true
            }
        } catch {
            failed = true
        }
    }
}

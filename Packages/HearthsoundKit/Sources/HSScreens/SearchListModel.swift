// SPDX-License-Identifier: MPL-2.0
// SearchListModel: one search kind's full list, paged by cursor.
import Foundation
import HSEvents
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

    /// The waiting offline changes to show over every new page.
    package var waitingChanges: (() -> [EntityChange])?

    private let loadPage: @MainActor (String?) async throws -> SearchPage
    private var cursor: String?
    private var seen = Set<String>()
    private var loadTask: Task<Void, Never>?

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
        await runLoad()
    }

    /// Asks for the failed page again, keeping what is loaded.
    package func retry() async {
        failed = false
        await runLoad()
    }

    /// Starts one load, or waits for the one already running.
    ///
    /// The load runs in a task the model owns, so a row that scrolls away and
    /// cancels its own task does not cancel the page.
    private func runLoad() async {
        if let loadTask {
            await loadTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.load()
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    /// Updates loaded rows from an optimistic change.
    ///
    /// - Parameter change: The change to apply.
    package func apply(_ change: EntityChange) {
        switch kind {
        case .tracks:
            for index in songs.indices where songs[index].id == change.id {
                songs[index] = songs[index].applying(change)
            }
        case .albums:
            guard let inLibrary = change.inLibrary else { return }
            for index in albums.indices where albums[index].id == change.id {
                albums[index] = albums[index].withInLibrary(inLibrary)
            }
        case .artists:
            guard let inLibrary = change.inLibrary else { return }
            for index in artists.indices where artists[index].id == change.id {
                artists[index] = artists[index].withInLibrary(inLibrary)
            }
        }
    }

    /// Updates loaded songs from an event.
    ///
    /// - Parameter event: The event to apply.
    package func apply(_ event: ServerEvent) {
        guard kind == .tracks else { return }
        switch event {
        case .trackAvailability(let songID, let availability):
            guard let index = songs.firstIndex(where: { $0.id == songID }) else { return }
            songs[index] = songs[index].withAvailability(availability)
        case .acquisitionUpdated(let acquisition):
            guard let index = songs.firstIndex(where: { $0.id == acquisition.targetID }) else {
                return
            }
            let availability: Availability
            switch acquisition.state {
            case .completed:
                availability = .local
            case .failed, .cancelled:
                availability = .unavailable
            default:
                availability = .acquiring
            }
            songs[index] = songs[index].withAvailability(availability)
        default:
            break
        }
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
            for change in waitingChanges?() ?? [] {
                apply(change)
            }
            failed = false
            if let next = page.nextCursor, !next.isEmpty {
                cursor = next
            } else {
                isComplete = true
            }
        } catch let error as HSError where error == .cancelled {
            // A cancelled request leaves the list as it was.
        } catch is CancellationError {
            // A cancelled request leaves the list as it was.
        } catch {
            failed = true
        }
    }
}

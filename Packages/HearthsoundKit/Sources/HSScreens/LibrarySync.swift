// SPDX-License-Identifier: MPL-2.0
// LibrarySync: keeps the local library database in step with the server.
import Foundation
import HSEvents
import HSModel
import HSNativeAPI
import HSRestAPI
import HSStore
import HSTransport

/// Refreshes the local library from the server and applies library events.
///
/// A failed refresh leaves the stored data as it is. A full refresh runs one
/// at a time and repeats once when asked again while running.
@MainActor
package final class LibrarySync {
    /// One part of the library that can be refreshed.
    package enum Part: Hashable, Sendable {
        /// The playlist list.
        case playlists
        /// The album list, all pages.
        case albums
        /// The artist list.
        case artists
        /// The recently played list.
        case recent
        /// One song list.
        case songs(SongCollection)
    }

    /// Called when the server rejects the credential.
    package var onUnauthorized: (() -> Void)?

    private var native: NativeAPI
    private var rest: RestClient
    private let store: LibraryStore
    private let clock: any HSTiming
    private var refreshTask: Task<Void, Never>?
    private var refreshPending = false
    private var libraryChangedTask: Task<Void, Never>?

    /// Creates a sync over the current clients and the library store.
    ///
    /// - Parameters:
    ///   - native: The native API client.
    ///   - rest: The REST client.
    ///   - store: The local library database.
    ///   - clock: The clock for the library change debounce.
    package init(
        native: NativeAPI,
        rest: RestClient,
        store: LibraryStore,
        clock: any HSTiming = SystemTiming()
    ) {
        self.native = native
        self.rest = rest
        self.store = store
        self.clock = clock
    }

    /// Replaces the API clients after a key change.
    ///
    /// - Parameters:
    ///   - native: The new native API client.
    ///   - rest: The new REST client.
    package func update(native: NativeAPI, rest: RestClient) {
        self.native = native
        self.rest = rest
    }

    /// Fetches and stores one part of the library.
    ///
    /// A failed fetch leaves the stored data unchanged.
    ///
    /// - Parameter part: The part to refresh.
    /// - Returns: The error that stopped the refresh, or nil on success.
    package func refresh(_ part: Part) async -> HSError? {
        switch part {
        case .playlists:
            do {
                let playlists = try await rest.playlists()
                await store.replacePlaylists(playlists)
                return nil
            } catch {
                return report(error)
            }
        case .albums:
            do {
                let albums = try await fetchAllAlbums()
                await store.replaceAlbums(albums)
                return nil
            } catch {
                return report(error)
            }
        case .artists:
            do {
                let artists = try await rest.artists()
                await store.replaceArtists(artists)
                return nil
            } catch {
                return report(error)
            }
        case .recent:
            do {
                let items = try await native.recentItems()
                await store.replaceRecent(items)
                return nil
            } catch {
                return report(error)
            }
        case .songs(let collection):
            let revision = await playlistRevision(for: collection)
            return await refreshSongs(collection, revision: revision)
        }
    }

    /// Refreshes the whole library, one run at a time.
    ///
    /// The order is recent items, playlists, the changed playlists' songs,
    /// liked songs, artists and albums. A run asked for while another runs
    /// repeats once the current one ends.
    package func refreshAll() {
        guard refreshTask == nil else {
            refreshPending = true
            return
        }
        refreshPending = false
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await self.runRefreshAll()
            self.refreshTask = nil
            if self.refreshPending {
                self.refreshPending = false
                self.refreshAll()
            }
        }
    }

    /// Applies one server event to the stored library.
    ///
    /// - Parameter event: The event to apply.
    package func apply(_ event: ServerEvent) {
        switch event {
        case .playlistChanged(let id):
            Task { [weak self] in
                guard let self else { return }
                let error = await self.refresh(.playlists)
                guard !self.stops(error) else { return }
                _ = await self.refresh(.songs(.playlist(id)))
            }
        case .libraryChanged:
            scheduleLibraryChangedRefresh()
        case .trackAvailability(let songID, let availability):
            Task { [weak self] in
                await self?.store.setAvailability(availability, songID: songID)
            }
        default:
            break
        }
    }

    // MARK: - Refresh steps

    /// Runs one full refresh in the planned order.
    private func runRefreshAll() async {
        var error = await refresh(.recent)
        if stops(error) { return }

        error = await refresh(.playlists)
        if stops(error) { return }

        // Playlists whose stored songs are missing or from another revision.
        let stale: [Playlist]
        do {
            let latest = try await rest.playlists()
            stale = latest.filter { playlist in
                store.revision(of: .playlist(playlist.id)) != playlist.changed
            }
        } catch {
            return
        }
        var playlistError: HSError?
        var index = 0
        while index < stale.count {
            let batch = Array(stale[index..<min(index + 3, stale.count)])
            let results = await withTaskGroup(of: HSError?.self) { group -> [HSError?] in
                for playlist in batch {
                    group.addTask { [weak self] in
                        guard let self else { return nil }
                        return await self.refreshSongs(.playlist(playlist.id), revision: playlist.changed)
                    }
                }
                var collected: [HSError?] = []
                for await result in group {
                    collected.append(result)
                }
                return collected
            }
            playlistError = results.compactMap { $0 }.first { stops($0) }
            if playlistError != nil { return }
            index += batch.count
        }

        error = await refreshSongs(.liked, revision: nil)
        if stops(error) { return }

        error = await refresh(.artists)
        if stops(error) { return }

        error = await refresh(.albums)
        _ = error
    }

    /// Fetches one page after another until the last page is not full.
    private func fetchAllAlbums() async throws -> [Album] {
        let pageSize = 500
        var albums: [Album] = []
        var offset = 0
        while true {
            let page = try await rest.albums(offset: offset, count: pageSize)
            albums.append(contentsOf: page)
            if page.count < pageSize { break }
            offset += page.count
        }
        return albums
    }

    /// Fetches and stores one song list with a known revision.
    ///
    /// - Parameters:
    ///   - collection: The list to read.
    ///   - revision: The change marker to store, for playlists.
    /// - Returns: The error, or nil on success.
    private func refreshSongs(_ collection: SongCollection, revision: String?) async -> HSError? {
        do {
            let songs = try await native.songs(in: collection)
            await store.replaceSongs(songs, in: collection, revision: revision)
            return nil
        } catch {
            return report(error)
        }
    }

    /// Reads a playlist's change marker from the playlist list.
    private func playlistRevision(for collection: SongCollection) async -> String? {
        guard case .playlist(let id) = collection else { return nil }
        let playlists = try? await rest.playlists()
        return playlists?.first { $0.id == id }?.changed
    }

    /// Waits two seconds after the last library change, then refreshes liked
    /// songs, artists and albums once.
    private func scheduleLibraryChangedRefresh() {
        libraryChangedTask?.cancel()
        libraryChangedTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: 2)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            var error = await self.refreshSongs(.liked, revision: nil)
            if self.stops(error) { return }
            error = await self.refresh(.artists)
            if self.stops(error) { return }
            _ = await self.refresh(.albums)
        }
    }

    /// Maps a thrown error to an `HSError`, notifying on unauthorized.
    private func report(_ error: any Error) -> HSError {
        let mapped = error as? HSError ?? .decoding
        if mapped == .unauthorized {
            onUnauthorized?()
        }
        return mapped
    }

    /// Whether a refresh error means the run must stop.
    private func stops(_ error: HSError?) -> Bool {
        guard let error else { return false }
        switch error {
        case .unauthorized, .offline, .unreachable:
            return true
        default:
            return false
        }
    }
}

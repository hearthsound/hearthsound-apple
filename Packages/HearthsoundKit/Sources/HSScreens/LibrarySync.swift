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
    private var isStopped = false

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

    /// Stops every refresh and event follow-up for good, as on sign-out.
    ///
    /// Cancels the running refresh and the debounced library change refresh,
    /// and drops any queued full refresh. A stopped sync starts no request; a
    /// new session makes a new sync.
    package func stop() {
        isStopped = true
        refreshPending = false
        refreshTask?.cancel()
        refreshTask = nil
        libraryChangedTask?.cancel()
        libraryChangedTask = nil
    }

    /// Fetches and stores one part of the library.
    ///
    /// A failed fetch leaves the stored data unchanged. A stopped sync returns
    /// nil without a request.
    ///
    /// - Parameter part: The part to refresh.
    /// - Returns: The error that stopped the refresh, or nil on success.
    package func refresh(_ part: Part) async -> HSError? {
        guard !isStopped else { return nil }
        switch part {
        case .playlists:
            switch await refreshPlaylists() {
            case .success:
                return nil
            case .failure(let error):
                return error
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
        guard !isStopped else { return }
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
        guard !isStopped else { return }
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

        // Playlists whose stored songs are missing or from another revision.
        // A failure that does not stop the run leaves no playlist as changed.
        let playlistResult = await refreshPlaylists()
        if case .failure(let failure) = playlistResult, stops(failure) { return }
        let latest = (try? playlistResult.get()) ?? []
        let stale = latest.filter { playlist in
            store.revision(of: .playlist(playlist.id)) != playlist.changed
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
    ///
    /// Keeps the first album of each id and advances by the rows the server
    /// sent, so a list that shifts between pages neither ends early nor stores
    /// an album twice.
    private func fetchAllAlbums() async throws -> [Album] {
        let pageSize = 500
        var albums: [Album] = []
        var seen = Set<String>()
        var offset = 0
        while true {
            let page = try await rest.albums(offset: offset, count: pageSize)
            for album in page.albums where seen.insert(album.id).inserted {
                albums.append(album)
            }
            if page.rowCount < pageSize { break }
            offset += page.rowCount
        }
        return albums
    }

    /// Fetches and stores the playlist list once.
    ///
    /// A stopped sync returns an empty list without a request.
    ///
    /// - Returns: The fetched playlists, or the mapped error.
    private func refreshPlaylists() async -> Result<[Playlist], HSError> {
        guard !isStopped else { return .success([]) }
        do {
            let playlists = try await rest.playlists()
            await store.replacePlaylists(playlists)
            return .success(playlists)
        } catch {
            return .failure(report(error))
        }
    }

    /// Fetches and stores one song list with a known revision.
    ///
    /// A stopped sync returns nil without a request.
    ///
    /// - Parameters:
    ///   - collection: The list to read.
    ///   - revision: The change marker to store, for playlists.
    /// - Returns: The error, or nil on success.
    private func refreshSongs(_ collection: SongCollection, revision: String?) async -> HSError? {
        guard !isStopped else { return nil }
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

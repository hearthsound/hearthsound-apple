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
        /// One album's page and its tracks.
        case album(String)
        /// One artist's page and its top songs.
        case artist(String)
        /// One album list, in the chosen order.
        case albumList(AlbumOrder)
        /// One artist list, in the chosen order.
        case artistList(ArtistSort)
        /// The genre list.
        case genres
        /// One Home shelf's source.
        case home(HomeSection)
        /// One Home section's full list.
        case homeList(HomeSection)
    }

    /// The number of items one Home shelf asks for.
    package static let homeShelfSize = 20
    /// The number of albums a Home long list or random draw asks for.
    package static let homeLongListSize = 100
    /// How many recommended stations the shelf asks for: the server's most.
    package static let recommendedStationsLimit = 24
    /// How far back the Recently Added window reaches.
    package static let recentlyAddedWindow: TimeInterval = 7 * 24 * 60 * 60
    /// The page size of a paged album list.
    private static let albumPageSize = 500
    /// The page size of a full Home album list.
    private static let homePageSize = 500

    /// Called when the server rejects the credential.
    package var onUnauthorized: (() -> Void)?
    /// Called when the debounced library change refresh starts.
    package var onLibraryChanged: (() -> Void)?
    /// Called after a song list was stored, with the collection, the songs in list order and whether the list is complete.
    package var onSongsRead: ((SongCollection, [Song], Bool) -> Void)?
    /// Called after the playlist list was stored.
    package var onPlaylistsRead: (([Playlist]) -> Void)?
    /// The albums and artists the listener changed just now. An answer may be
    /// older than such a change, so it does not overwrite their stored status.
    package var unsettledIDs: () -> Set<String> = { [] }

    private var native: NativeAPI
    private var rest: RestClient
    private let store: LibraryStore
    private let clock: any HSTiming
    private let now: @Sendable () -> Date
    private var refreshTask: Task<Void, Never>?
    private var refreshPending = false
    private var runningParts: [Part: Task<HSError?, Never>] = [:]
    /// Counts client changes, so a read through the old clients does not end the entry of a newer one.
    private var clientGeneration = 0
    /// How many ordered reads were started; the number of a read tells which one is newer.
    private var startedReads = 0
    /// The newest stored read of each ordered list, by list key.
    private var storedReads: [String: Int] = [:]
    private var libraryChangedTask: Task<Void, Never>?
    private var isStopped = false
    private var starredTask: Task<Result<(albums: [Album], artists: [Artist]), HSError>, Never>?
    private var starredToken: UUID?

    /// Creates a sync over the current clients and the library store.
    ///
    /// - Parameters:
    ///   - native: The native API client.
    ///   - rest: The REST client.
    ///   - store: The local library database.
    ///   - clock: The clock for the library change debounce.
    ///   - now: The current time, for the Recently Added window.
    package init(
        native: NativeAPI,
        rest: RestClient,
        store: LibraryStore,
        clock: any HSTiming = SystemTiming(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.native = native
        self.rest = rest
        self.store = store
        self.clock = clock
        self.now = now
    }

    /// Replaces the API clients after a key change. A refresh asked for from now on does not join one that
    /// still runs with the old key.
    ///
    /// - Parameters:
    ///   - native: The new native API client.
    ///   - rest: The new REST client.
    package func update(native: NativeAPI, rest: RestClient) {
        self.native = native
        self.rest = rest
        clientGeneration += 1
        runningParts = [:]
        starredTask = nil
        starredToken = nil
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
        starredTask?.cancel()
        starredTask = nil
        starredToken = nil
        runningParts = [:]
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
        if let running = runningParts[part] {
            return await running.value
        }
        let generation = clientGeneration
        let task = Task { @MainActor [weak self] () -> HSError? in
            guard let self else { return nil }
            let result = await self.performRefresh(part)
            if self.clientGeneration == generation {
                self.runningParts[part] = nil
            }
            return result
        }
        runningParts[part] = task
        return await task.value
    }

    /// Fetches and stores one part with an answer that is newer than a change just made on the server.
    ///
    /// A refresh that already runs may carry the state from before the change, so it ends first.
    ///
    /// - Parameter part: The part to refresh.
    /// - Returns: The error that stopped the refresh, or nil on success.
    package func refreshAfterChange(_ part: Part) async -> HSError? {
        if let running = runningParts[part] {
            _ = await running.value
        }
        return await refresh(part)
    }

    /// Removes a playlist that was deleted on the server, then reads the playlists and Recently Played.
    ///
    /// Playlist reads that started before the deletion are not stored any more, so they cannot bring it back.
    ///
    /// - Parameter id: The playlist's client id.
    package func playlistDeleted(_ id: String) async {
        guard !isStopped else { return }
        storedReads[Self.playlistsReadKey] = startedReads
        await store.removePlaylist(id)
        _ = await refreshAfterChange(.playlists)
        _ = await refreshAfterChange(.recent)
        apply(.libraryChanged)
    }

    /// The key of the playlist list among the ordered reads.
    private static let playlistsReadKey = "playlists"
    /// The reads that have started and not ended yet.
    private var activeReads: Set<Int> = []
    /// Actions waiting for the reads that ran when they were registered to end.
    private var readWaiters: [ReadWaiter] = []

    /// An action waiting for a set of reads to end.
    private struct ReadWaiter {
        let reads: Set<Int>
        let action: @MainActor () async -> Void
        let continuation: CheckedContinuation<Void, Never>
    }

    /// Numbers a read that is about to start.
    ///
    /// - Returns: The read's number, larger than that of every earlier read.
    private func beginRead() -> Int {
        startedReads += 1
        activeReads.insert(startedReads)
        return startedReads
    }

    /// Marks one read as ended and runs the actions that waited for it.
    ///
    /// - Parameter read: The number from `beginRead()`.
    private func endRead(_ read: Int) {
        activeReads.remove(read)
        var waiting = readWaiters
        readWaiters = []
        for waiter in waiting {
            if waiter.reads.isDisjoint(with: activeReads) {
                let action = waiter.action
                let continuation = waiter.continuation
                Task { @MainActor in
                    await action()
                    continuation.resume()
                }
            } else {
                readWaiters.append(waiter)
            }
        }
        _ = waiting
    }

    /// Runs an action once every read running now has ended.
    ///
    /// - Parameter action: What to do when the reads are done, such as removing a sent pending row.
    package func whenReadsFinish(_ action: @escaping @MainActor () async -> Void) async {
        let reads = activeReads
        if reads.isEmpty {
            await action()
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            readWaiters.append(ReadWaiter(reads: reads, action: action, continuation: continuation))
        }
    }

    /// Whether a finished read may be stored: no read that started later was stored before it.
    ///
    /// - Parameters:
    ///   - read: The number from `beginRead()`.
    ///   - key: The list that was read.
    /// - Returns: True when the answer is the newest for its list, which it then counts as.
    private func claimStore(_ read: Int, of key: String) -> Bool {
        guard read > storedReads[key, default: 0] else { return false }
        storedReads[key] = read
        return true
    }

    /// Fetches and stores one part without coalescing callers.
    ///
    /// - Parameter part: The part to refresh.
    /// - Returns: The error that stopped the refresh, or nil on success.
    private func performRefresh(_ part: Part) async -> HSError? {
        guard !isStopped else { return nil }
        let read = beginRead()
        defer { endRead(read) }
        switch part {
        case .playlists:
            switch await refreshPlaylists() {
            case .success:
                return nil
            case .failure(let error):
                return error
            }
        case .albums:
            return await refreshAlbumList()
        case .artists:
            do {
                let list = try await rest.artists()
                await save(list.statuses)
                await store.replaceArtists(list.artists, unsettled: unsettledIDs())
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
        case .album(let id):
            return await refreshAlbumPage(id)
        case .artist(let id):
            return await refreshArtistPage(id)
        case .albumList(let order):
            return await refreshAlbumList(order)
        case .artistList(let sort):
            return await refreshArtistList(sort)
        case .genres:
            do {
                let genres = try await rest.genres()
                await store.replacePage(genres, key: .genres)
                return nil
            } catch {
                return report(error)
            }
        case .home(let section):
            return await refreshHome(section)
        case .homeList(let section):
            return await refreshHomeList(section)
        }
    }

    /// Reads the playlist list, the songs of the changed wanted playlists and Liked Songs, for a
    /// background refresh.
    ///
    /// - Parameters:
    ///   - playlists: The ids of the playlists that are download sources.
    ///   - liked: Whether Liked Songs is a download source.
    /// - Returns: The error that stopped the run, or nil when it finished or stopped early.
    package func refreshForDownloads(playlists: Set<String>, liked: Bool) async -> HSError? {
        guard !isStopped else { return nil }
        let playlistResult = await refreshPlaylists()
        if case .failure(let failure) = playlistResult, stops(failure) { return failure }
        let latest = (try? playlistResult.get()) ?? []
        let stale = latest.filter { playlist in
            playlists.contains(playlist.id)
                && (store.revision(of: .playlist(playlist.id)) != playlist.changed || playlist.changed.isEmpty)
        }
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
            if let error = results.compactMap({ $0 }).first(where: stops) { return error }
            index += batch.count
        }
        if liked {
            return await refreshSongs(.liked, revision: nil)
        }
        return nil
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
                _ = await self?.refreshPlaylist(id, onlyIfChanged: true)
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

    /// Fetches and stores the alphabetical album list.
    private func refreshAlbumList() async -> HSError? {
        do {
            let albums = try await fetchAllAlbums(order: .sorted(.name))
            await store.replaceAlbums(albums, unsettled: unsettledIDs())
            return nil
        } catch {
            return report(error)
        }
    }

    /// Fetches and stores one album list in a chosen order.
    ///
    /// The alphabetical order is the existing album table; random is one
    /// request, never paged, because each page would be a new draw; every
    /// other order pages by 500 to the end into its own page.
    private func refreshAlbumList(_ order: AlbumOrder) async -> HSError? {
        guard !isStopped else { return nil }
        if order == .sorted(.name) {
            return await refreshAlbumList()
        }
        do {
            let albums: [Album]
            if order == .sorted(.random) {
                let page = try await albumPage(order, offset: 0, count: Self.albumPageSize)
                albums = page.albums
            } else {
                albums = try await fetchAllAlbums(order: order)
            }
            await store.replacePage(albums, key: .albums(order))
            return nil
        } catch {
            return report(error)
        }
    }

    /// Fetches and stores one artist list in a chosen order.
    private func refreshArtistList(_ sort: ArtistSort) async -> HSError? {
        guard !isStopped else { return nil }
        if sort == .name {
            return await refresh(.artists)
        }
        do {
            let list = try await rest.artists(sort: sort)
            await save(list.statuses)
            await store.replacePage(list.artists, key: .artists(sort))
            return nil
        } catch {
            return report(error)
        }
    }

    /// Fetches and stores one album's page and its tracks.
    ///
    /// The read is numbered like a song list read, so an older answer never replaces a newer one.
    private func refreshAlbumPage(_ id: String) async -> HSError? {
        guard !isStopped else { return nil }
        let read = beginRead()
        defer { endRead(read) }
        do {
            let page = try await native.albumPage(id: id)
            await save([
                id: EntityStatus(feedback: page.detail.feedback, inLibrary: page.detail.inLibrary),
            ])
            await store.replacePage(page.detail, key: .album(id))
            if claimStore(read, of: "album:\(id)") {
                await store.replaceSongs(page.songs, in: .album(id), revision: nil)
                onSongsRead?(.album(id), page.songs, false)
            }
            return nil
        } catch {
            return report(error)
        }
    }

    /// Fetches and stores one artist's page and its top songs.
    ///
    /// The top songs land in the artist preview collection the page draws.
    private func refreshArtistPage(_ id: String) async -> HSError? {
        guard !isStopped else { return nil }
        do {
            let page = try await native.artistPage(id: id)
            await save([
                id: EntityStatus(feedback: page.detail.feedback, inLibrary: page.detail.inLibrary),
            ])
            await store.replacePage(page.detail, key: .artist(id))
            await store.replaceSongs(page.topSongs, in: .artistPreview(id), revision: nil)
            return nil
        } catch {
            return report(error)
        }
    }

    /// Fetches and stores one Home shelf's source.
    ///
    /// Liked albums and liked artists share one starred read that stores both
    /// full lists. Recently Played, Generated Playlists, Liked Songs and
    /// Random Songs refresh their own store parts instead of a shelf page.
    private func refreshHome(_ section: HomeSection) async -> HSError? {
        guard !isStopped else { return nil }
        switch section {
        case .recentlyPlayed:
            return await refresh(.recent)
        case .generatedPlaylists:
            return await refresh(.playlists)
        case .likedSongs:
            return await refreshSongs(.liked, revision: nil)
        case .randomSongs:
            return await refreshSongs(.random, revision: nil)
        case .likedAlbums, .likedArtists:
            switch await starred() {
            case .failure(let error):
                return error
            case .success(let lists):
                await store.replacePage(
                    HomeShelf(items: lists.albums.map { .album($0) }),
                    key: .home(.likedAlbums)
                )
                await store.replacePage(
                    HomeShelf(items: lists.artists.map { .artist($0) }),
                    key: .home(.likedArtists)
                )
                return nil
            }
        case .recommendedAlbums:
            do {
                let result = try await rest.recommendedAlbums(count: Self.homeShelfSize)
                await save(result.statuses)
                await store.replacePage(
                    HomeShelf(items: result.albums.prefix(Self.homeShelfSize).map { .album($0) }),
                    key: .home(section)
                )
                return nil
            } catch {
                return report(error)
            }
        case .recommendedStations:
            do {
                let stations = try await native.stations(limit: Self.recommendedStationsLimit)
                await store.replacePage(
                    HomeShelf(items: stations.prefix(Self.recommendedStationsLimit).map { .station($0) }),
                    key: .home(section)
                )
                return nil
            } catch {
                return report(error)
            }
        case .becauseYouListen:
            do {
                let result = try await rest.similarArtistAlbums(count: Self.homeShelfSize)
                await save(result.statuses)
                await store.replacePage(
                    HomeShelf(
                        items: result.albums.prefix(Self.homeShelfSize).map { .album($0) },
                        seedName: result.seedName
                    ),
                    key: .home(section)
                )
                return nil
            } catch {
                return report(error)
            }
        case .recentlyAdded:
            do {
                let page = try await albumPage(.sorted(.newest), offset: 0, count: Self.homeShelfSize)
                let albums = Self.withinRecentlyAddedWindow(
                    page.albums,
                    created: page.created,
                    now: now()
                )
                await store.replacePage(
                    HomeShelf(items: albums.prefix(Self.homeShelfSize).map { .album($0) }),
                    key: .home(section)
                )
                return nil
            } catch {
                return report(error)
            }
        case .mostPlayed, .highestRated, .randomAlbums:
            let sort: AlbumSort
            switch section {
            case .mostPlayed: sort = .frequent
            case .highestRated: sort = .highest
            default: sort = .random
            }
            do {
                let page = try await albumPage(.sorted(sort), offset: 0, count: Self.homeShelfSize)
                await store.replacePage(
                    HomeShelf(items: page.albums.prefix(Self.homeShelfSize).map { .album($0) }),
                    key: .home(section)
                )
                return nil
            } catch {
                return report(error)
            }
        }
    }

    /// Fetches and stores one Home section's full list.
    ///
    /// Recommended, similar and random albums ask for 100 in one request.
    /// Recently Added, Most Played and Highest Rated page by 500 to the end,
    /// and Recently Added stops at the first page with no album of the last
    /// week. Every other section answers whole from its shelf source, so it
    /// has no separate list.
    private func refreshHomeList(_ section: HomeSection) async -> HSError? {
        guard !isStopped else { return nil }
        switch section {
        case .recommendedAlbums:
            do {
                let result = try await rest.recommendedAlbums(count: Self.homeLongListSize)
                await save(result.statuses)
                await store.replacePage(
                    HomeShelf(items: result.albums.map { .album($0) }),
                    key: .homeList(section)
                )
                return nil
            } catch {
                return report(error)
            }
        case .becauseYouListen:
            do {
                let result = try await rest.similarArtistAlbums(count: Self.homeLongListSize)
                await save(result.statuses)
                await store.replacePage(
                    HomeShelf(items: result.albums.map { .album($0) }, seedName: result.seedName),
                    key: .homeList(section)
                )
                return nil
            } catch {
                return report(error)
            }
        case .randomAlbums:
            do {
                let page = try await albumPage(
                    .sorted(.random),
                    offset: 0,
                    count: Self.homeLongListSize
                )
                await store.replacePage(
                    HomeShelf(items: page.albums.map { .album($0) }),
                    key: .homeList(section)
                )
                return nil
            } catch {
                return report(error)
            }
        case .recentlyAdded:
            do {
                let cutoff = now()
                var albums: [Album] = []
                var seen = Set<String>()
                var offset = 0
                while !isStopped {
                    let page = try await albumPage(
                        .sorted(.newest),
                        offset: offset,
                        count: Self.homePageSize
                    )
                    let recent = Self.withinRecentlyAddedWindow(
                        page.albums,
                        created: page.created,
                        now: cutoff
                    )
                    for album in recent where seen.insert(album.id).inserted {
                        albums.append(album)
                    }
                    if recent.isEmpty || page.rowCount < Self.homePageSize { break }
                    offset += page.rowCount
                }
                await store.replacePage(
                    HomeShelf(items: albums.map { .album($0) }),
                    key: .homeList(section)
                )
                return nil
            } catch {
                return report(error)
            }
        case .mostPlayed, .highestRated:
            let sort: AlbumSort = section == .mostPlayed ? .frequent : .highest
            do {
                var albums: [Album] = []
                var seen = Set<String>()
                var offset = 0
                while !isStopped {
                    let page = try await albumPage(
                        .sorted(sort),
                        offset: offset,
                        count: Self.homePageSize
                    )
                    for album in page.albums where seen.insert(album.id).inserted {
                        albums.append(album)
                    }
                    if page.rowCount < Self.homePageSize { break }
                    offset += page.rowCount
                }
                await store.replacePage(
                    HomeShelf(items: albums.map { .album($0) }),
                    key: .homeList(section)
                )
                return nil
            } catch {
                return report(error)
            }
        case .recentlyPlayed, .generatedPlaylists, .likedAlbums, .likedArtists, .likedSongs,
             .randomSongs, .recommendedStations:
            return nil
        }
    }

    /// Filters albums to the ones created within the last seven days.
    ///
    /// An album without a creation date cannot prove it is recent and is left
    /// out, as on the web.
    ///
    /// - Parameters:
    ///   - albums: The albums of a newest page, in order.
    ///   - created: Each album's creation date, by album id.
    ///   - now: The moment the window is measured from.
    /// - Returns: The albums inside the window, in their original order.
    package static func withinRecentlyAddedWindow(
        _ albums: [Album],
        created: [String: Date],
        now: Date
    ) -> [Album] {
        albums.filter { album in
            guard let date = created[album.id] else { return false }
            return now.timeIntervalSince(date) <= recentlyAddedWindow
        }
    }

    /// Reads the liked albums and artists once for all callers waiting on it.
    private func starred() async -> Result<(albums: [Album], artists: [Artist]), HSError> {
        let read = beginRead()
        defer { endRead(read) }
        guard !isStopped else { return .success(([], [])) }
        if let existing = starredTask {
            return await existing.value
        }
        let token = UUID()
        starredToken = token
        let task = Task { [weak self] () -> Result<(albums: [Album], artists: [Artist]), HSError> in
            guard let self else { return .failure(.cancelled) }
            do {
                let lists = try await self.rest.starred()
                await self.save(lists.statuses)
                let liked = Set(lists.albums.map(\.id)).union(lists.artists.map(\.id))
                await self.store.clearLikes(except: liked.union(self.unsettledIDs()))
                return .success((lists.albums, lists.artists))
            } catch {
                return .failure(self.report(error))
            }
        }
        starredTask = task
        let result = await task.value
        if starredToken == token {
            starredToken = nil
            starredTask = nil
        }
        return result
    }

    /// Reads one page of albums and saves the opinion and library membership
    /// each album row carries.
    ///
    /// - Parameters:
    ///   - order: The sort order or genre the list is in.
    ///   - offset: How many albums to skip.
    ///   - count: The page size.
    /// - Returns: The album page.
    /// - Throws: `HSError` when the request fails.
    private func albumPage(
        _ order: AlbumOrder,
        offset: Int,
        count: Int
    ) async throws -> AlbumPage {
        let page = try await rest.albums(order, offset: offset, count: count)
        await save(page.statuses)
        return page
    }

    /// Stores the opinions and library memberships an answer carried, leaving
    /// out what the listener changed just now.
    ///
    /// - Parameter statuses: The statuses by entity id.
    private func save(_ statuses: [String: EntityStatus]) async {
        let unsettled = unsettledIDs()
        await store.saveStatuses(
            unsettled.isEmpty ? statuses : statuses.filter { !unsettled.contains($0.key) }
        )
    }

    /// Fetches all pages of one album order.
    ///
    /// Keeps the first album of each id and advances by the rows the server
    /// sent, so a list that shifts between pages neither ends early nor stores
    /// an album twice.
    private func fetchAllAlbums(order: AlbumOrder) async throws -> [Album] {
        var albums: [Album] = []
        var seen = Set<String>()
        var offset = 0
        while true {
            let page = try await albumPage(order, offset: offset, count: Self.albumPageSize)
            for album in page.albums where seen.insert(album.id).inserted {
                albums.append(album)
            }
            if page.rowCount < Self.albumPageSize { break }
            offset += page.rowCount
        }
        return albums
    }

    /// Refreshes one playlist: one `getPlaylists` read, then its songs with
    /// its change marker, or `.notFound` when the list no longer holds it.
    ///
    /// - Parameters:
    ///   - id: The playlist's client id.
    ///   - onlyIfChanged: Whether songs stored with the current change marker are kept without reading them
    ///     again. An event that echoes this app's own write asks for this.
    /// - Returns: The error, or nil on success.
    package func refreshPlaylist(_ id: String, onlyIfChanged: Bool = false) async -> HSError? {
        guard !isStopped else { return nil }
        switch await refreshPlaylists() {
        case .failure(let error):
            return error
        case .success(let playlists):
            guard let playlist = playlists.first(where: { $0.id == id }) else {
                return .notFound
            }
            if onlyIfChanged, !playlist.changed.isEmpty,
                store.revision(of: .playlist(id)) == playlist.changed {
                return nil
            }
            return await refreshSongs(.playlist(id), revision: playlist.changed)
        }
    }

    /// Fetches and stores the playlist list once.
    ///
    /// A stopped sync returns an empty list without a request.
    ///
    /// - Returns: The fetched playlists, or the mapped error.
    private func refreshPlaylists() async -> Result<[Playlist], HSError> {
        guard !isStopped else { return .success([]) }
        let read = beginRead()
        defer { endRead(read) }
        do {
            let playlists = try await rest.playlists()
            if claimStore(read, of: Self.playlistsReadKey) {
                await store.replacePlaylists(playlists)
                onPlaylistsRead?(playlists)
            }
            return .success(playlists)
        } catch {
            return .failure(report(error))
        }
    }

    /// Fetches and stores one song list with a known revision.
    ///
    /// The queue endpoint used for liked, playlist and artist songs carries no
    /// library flag, so their library membership is read from the
    /// availability endpoint. A library queue holds only library songs.
    ///
    /// A stopped sync returns nil without a request.
    ///
    /// - Parameters:
    ///   - collection: The list to read.
    ///   - revision: The change marker to store, for playlists.
    /// - Returns: The error, or nil on success.
    private func refreshSongs(_ collection: SongCollection, revision: String?) async -> HSError? {
        guard !isStopped else { return nil }
        let read = beginRead()
        defer { endRead(read) }
        do {
            let songs: [Song]
            let keepsDetails: Bool
            switch collection {
            case .liked, .playlist, .artist:
                let queued = try await native.songs(in: collection)
                songs = try await applyingLibraryState(queued)
                keepsDetails = true
            case .library:
                songs = try await native.songs(in: collection)
                keepsDetails = true
            case .album(let id):
                songs = try await native.albumPage(id: id).songs
                keepsDetails = false
            case .artistTop(let id):
                songs = try await native.artistTopSongs(id: id, limit: 100)
                keepsDetails = false
            case .artistPreview(let id):
                songs = try await native.artistTopSongs(id: id, limit: 5)
                keepsDetails = false
            case .random:
                songs = try await rest.randomSongs(count: Self.homeLongListSize)
                keepsDetails = false
            case .downloaded:
                return nil
            }
            if claimStore(read, of: collection.key) {
                await store.replaceSongs(songs, in: collection, revision: revision, keepsDetails: keepsDetails)
                onSongsRead?(collection, songs, isCompleteList(collection, songs: songs))
            }
            return nil
        } catch {
            return report(error)
        }
    }

    /// Whether a stored song list holds every song of its source.
    ///
    /// - Parameters:
    ///   - collection: The list's collection.
    ///   - songs: The songs that were stored.
    /// - Returns: True for the liked list, and for a playlist whose stored count matches the list length;
    ///   false for albums and every other collection.
    private func isCompleteList(_ collection: SongCollection, songs: [Song]) -> Bool {
        switch collection {
        case .liked:
            return true
        case .playlist(let id):
            guard let playlist = store.storedPlaylists()?.first(where: { $0.id == id }) else { return false }
            return playlist.songCount == songs.count
        default:
            return false
        }
    }

    /// Reads the caller's real library membership for songs that came from a
    /// queue, which carries no library flag.
    ///
    /// - Parameter songs: The songs from a queue.
    /// - Returns: The songs with the membership the availability endpoint
    ///   reports; a song the server omits keeps its queue value.
    /// - Throws: `HSError` when a request fails.
    private func applyingLibraryState(_ songs: [Song]) async throws -> [Song] {
        guard !songs.isEmpty else { return songs }
        var inLibrary: [String: Bool] = [:]
        let batchSize = 100
        var start = 0
        while start < songs.count {
            let end = min(start + batchSize, songs.count)
            let ids = songs[start..<end].map(\.id)
            for row in try await rest.availability(ids: ids) {
                inLibrary[row.id] = row.inLibrary
            }
            start = end
        }
        return songs.map { song in
            guard let isInLibrary = inLibrary[song.id] else { return song }
            return song.applying(EntityChange(id: song.id, inLibrary: isInLibrary))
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
            self.onLibraryChanged?()
            var error = await self.refreshSongs(.liked, revision: nil)
            if self.stops(error) { return }
            error = await self.refreshAfterChange(.artists)
            if self.stops(error) { return }
            _ = await self.refreshAfterChange(.albums)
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

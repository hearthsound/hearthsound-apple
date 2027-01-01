// SPDX-License-Identifier: MPL-2.0
// CarScreenModel: one open CarPlay list screen, following its data and playback state.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import HSStore
import Observation

/// One open CarPlay list screen.
///
/// It follows the library store's stream for its route, refreshes that part
/// through the library sync, and rebuilds its content when the playback state
/// or the connection status changes. It never reads the playback position.
@MainActor
@Observable
package final class CarScreenModel {
    /// The screen's route.
    package let route: CarRoute
    /// The screen's current content.
    package private(set) var content: CarContent = .loading
    /// Loads artwork images for the screen's rows.
    package var artwork: ArtworkLoader { session.artwork }

    private let session: SessionModel
    private let playback: PlaybackController
    private let store: LibraryStore
    private let sync: LibrarySync
    private let limits: @MainActor () -> CarLimits
    private var isActive = false
    private var latest: Latest?
    private var refreshError: HSError?
    private var isRefreshing = false
    private var refreshesAgain = false
    private var albumRevision = 0
    private var streamTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    /// The latest value a store stream delivered.
    private enum Latest {
        case recent([RecentItem]?)
        case playlists([Playlist]?)
        case artists([Artist]?)
        case albums([Album]?)
        case songs([Song]?)
        case downloaded(DownloadedState?)
    }

    /// What the downloaded screen shows: its sources and the stored playlist list.
    private struct DownloadedState {
        let sources: [DownloadSource]
        let playlists: [Playlist]?
    }

    /// Creates a screen model for a route.
    ///
    /// - Parameters:
    ///   - route: The screen's route.
    ///   - session: The signed-in session holding the library and playback.
    ///   - limits: Reads the car's current list limits.
    package init(
        route: CarRoute,
        session: SessionModel,
        limits: @escaping @MainActor () -> CarLimits
    ) {
        self.route = route
        self.session = session
        self.playback = session.playback
        self.store = session.library
        self.sync = session.sync
        self.limits = limits
    }

    /// The screen's title.
    package var title: CarText {
        switch route {
        case .home:
            return .home
        case .library:
            return .library
        case .playlists:
            return .playlists
        case .artists:
            return .artists
        case .albums:
            return .albums
        case .artist(let artist):
            return .literal(artist.name)
        case .songs(let collection, let title):
            if collection == .liked { return .likedSongs }
            if collection == .downloaded { return .downloaded }
            return .literal(title)
        case .queue:
            return .upNext
        case .downloaded:
            return .downloaded
        }
    }

    /// Starts following the store and playback state and refreshes this screen's part.
    package func start() {
        guard !isActive else { return }
        isActive = true
        switch route {
        case .home:
            consume(store.recentItems()) { .recent($0) }
        case .playlists:
            consume(store.playlists()) { .playlists($0) }
        case .artists:
            consume(store.artists()) { .artists($0) }
        case .albums:
            consume(store.albums(byArtist: nil)) { .albums($0) }
        case .artist(let artist):
            consume(store.albums(byArtist: artist.id)) { .albums($0) }
        case .songs(let collection, _):
            consume(store.songStream(in: collection)) { .songs($0) }
        case .downloaded:
            consumeDownloaded()
        case .library, .queue:
            break
        }
        rebuild()
        observePlayback()
        refreshOwnPart()
        if case .songs(.album(let id), _) = route {
            albumRevision = session.entityRevisions[id] ?? 0
            observeAlbum(id)
        }
    }

    /// Stops following streams and playback state.
    package func stop() {
        isActive = false
        streamTask?.cancel()
        streamTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
        refreshesAgain = false
    }

    /// Rebuilds the content, for example after the car's list limits change.
    package func reload() {
        rebuild()
    }

    /// Performs a row action that plays or picks music.
    ///
    /// - Parameter action: The row's action.
    /// - Returns: The playback outcome, or nil when the action opens a screen.
    package func perform(_ action: CarAction) async -> PickOutcome? {
        switch action {
        case .open:
            return nil
        case .queueIndex(let index):
            return await playback.pick(queueIndex: index)
        case .play(let startIndex):
            guard case .songs(let collection, _) = route,
                  case .songs(let stored) = latest,
                  let songs = stored,
                  songs.indices.contains(startIndex)
            else { return nil }
            let song = songs[startIndex]
            return await playback.pick(
                songs,
                startingAt: startIndex,
                shuffled: false,
                source: collection.playSource(startingAt: song)
            )
        case .shuffle:
            guard case .songs(let collection, _) = route,
                  case .songs(let stored) = latest,
                  let songs = stored,
                  !songs.isEmpty
            else { return nil }
            guard let start = playback.shuffleStart(in: songs) else { return nil }
            return await playback.pick(
                songs,
                startingAt: start,
                shuffled: true,
                source: collection.playSource(startingAt: nil)
            )
        }
    }

    // MARK: - Store stream

    /// The library part this screen refreshes when it opens.
    private var refreshPart: LibrarySync.Part? {
        switch route {
        case .home:
            return .recent
        case .playlists:
            return .playlists
        case .artists:
            return .artists
        case .albums:
            return .albums
        case .artist:
            return .albums
        case .songs(let collection, _):
            return .songs(collection)
        case .library, .queue, .downloaded:
            return nil
        }
    }

    /// Follows the download sources and the stored playlist list for the downloaded screen.
    private func consumeDownloaded() {
        streamTask?.cancel()
        let snapshots = AsyncStream<DownloadSnapshot?> { continuation in
            let task = Task { [store] in
                for await snapshot in store.downloadState() {
                    continuation.yield(snapshot)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        let combined: AsyncStream<DownloadedState?> = LibraryStreams.combine(
            snapshots,
            store.playlists()
        ) { snapshot, playlists -> DownloadedState? in
            guard let snapshot else { return nil }
            return DownloadedState(
                sources: snapshot.sources.compactMap(\.source),
                playlists: playlists
            )
        }
        streamTask = Task { [weak self] in
            for await value in combined {
                guard !Task.isCancelled, let self else { return }
                self.latest = .downloaded(value)
                self.rebuild()
            }
        }
    }

    /// Consumes one store stream, rebuilding the content on each value.
    private func consume<Value: Sendable>(
        _ stream: AsyncStream<Value>,
        wrap: @escaping @Sendable (Value) -> Latest
    ) {
        streamTask?.cancel()
        streamTask = Task { [weak self] in
            for await value in stream {
                guard !Task.isCancelled, let self else { return }
                self.latest = wrap(value)
                self.rebuild()
            }
        }
    }

    // MARK: - Playback observation

    /// Registers for the next change of the observed playback, session or store state.
    private func observePlayback() {
        guard isActive else { return }
        withObservationTracking {
            _ = playback.queue
            _ = playback.canAcquire
            _ = playback.pendingPick
            _ = session.connectionStatus
            _ = session.onDevice
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.rebuild()
                self.observePlayback()
                if self.refreshError != nil, self.session.connectionStatus == .online {
                    self.refreshOwnPart()
                }
            }
        }
    }

    /// Reads the open album again whenever the server stored more about it.
    ///
    /// The first look at an album may answer with a part of its songs; the server then fetches the rest and announces it.
    private func observeAlbum(_ id: String) {
        withObservationTracking {
            _ = session.entityRevisions[id]
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.observeAlbum(id)
                let revision = self.session.entityRevisions[id] ?? 0
                guard revision != self.albumRevision else { return }
                self.albumRevision = revision
                // A running refresh may have asked before the server knew more.
                self.refreshesAgain = self.isRefreshing
                self.refreshOwnPart()
            }
        }
    }

    /// Refreshes this screen's own library part, rebuilding on the result.
    private func refreshOwnPart() {
        guard let part = refreshPart, !isRefreshing, isActive else { return }
        isRefreshing = true
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            let error = await self.sync.refresh(part)
            self.isRefreshing = false
            guard self.isActive, !Task.isCancelled else { return }
            self.refreshError = error
            self.rebuild()
            if self.refreshesAgain {
                self.refreshesAgain = false
                self.refreshOwnPart()
            }
        }
    }

    // MARK: - Building

    /// Rebuilds the content from the latest store value and playback state.
    private func rebuild() {
        guard isActive else { return }
        let carLimits = limits()
        let playbackState = CarPlaybackState(playback: playback)
        let rule = session.playabilityRule
        let canPlay: (Song) -> Bool = { rule.canPlay($0) }
        let isOnPhone: (String) -> Bool = { rule.isOnPhone($0) }
        var built: CarContent
        switch route {
        case .home:
            built = CarContentBuilder.home(latestRecent, limits: carLimits)
        case .library:
            built = CarContentBuilder.library(limits: carLimits)
        case .playlists:
            built = CarContentBuilder.playlists(latestPlaylists, limits: carLimits)
        case .artists(let letters):
            built = CarContentBuilder.artists(latestArtists, letters: letters, limits: carLimits)
        case .albums(let letters):
            built = CarContentBuilder.albums(latestAlbums, letters: letters, limits: carLimits)
        case .artist(let artist):
            built = CarContentBuilder.artist(artist, albums: latestAlbums, limits: carLimits)
        case .songs(let collection, _):
            built = CarContentBuilder.songs(
                collection,
                songs: latestSongs,
                playback: playbackState,
                limits: carLimits,
                canPlay: canPlay,
                isOnPhone: isOnPhone
            )
        case .queue:
            built = CarContentBuilder.queue(
                playback: playbackState,
                limits: carLimits,
                canPlay: canPlay,
                isOnPhone: isOnPhone
            )
        case .downloaded:
            var sources: [DownloadSource] = []
            var playlists: [Playlist]?
            if case .downloaded(let value) = latest, let value {
                sources = value.sources
                playlists = value.playlists
            }
            let albumIDs: [String] = sources.compactMap { source in
                if case .album(let id) = source { return id }
                return nil
            }
            built = CarContentBuilder.downloaded(
                sources: sources,
                playlists: playlists,
                albumTitles: store.albumTitles(ids: albumIDs),
                limits: carLimits
            )
        }
        // A list that was never stored shows why it cannot load instead of spinning forever.
        if case .loading = built.state, let error = refreshError {
            built = CarContent.empty(failureText(for: error))
        }
        let header: CarConnectionHeader?
        switch session.connectionStatus {
        case .online, .checking:
            header = nil
        case .offline:
            header = .offline
        case .unreachable:
            header = .serverNotReachable
        }
        content = CarContentBuilder.applying(header, to: built)
    }

    /// The text shown when this screen's first refresh failed and no data exists.
    private func failureText(for error: HSError) -> CarText {
        switch error {
        case .offline:
            return .offline
        case .unauthorized:
            return .notSignedIn
        default:
            return routeEmptyText
        }
    }

    /// The empty-state text of this route.
    private var routeEmptyText: CarText {
        switch route {
        case .home:
            return .nothingPlayedYet
        case .playlists:
            return .noPlaylists
        case .artists, .artist:
            return .noArtists
        case .albums:
            return .noAlbums
        case .downloaded:
            return .noDownloads
        case .library, .songs, .queue:
            return .noSongs
        }
    }

    /// The latest recent items delivered, if the route follows them.
    private var latestRecent: [RecentItem]? {
        if case .recent(let items) = latest { return items }
        return nil
    }

    /// The latest playlists delivered, if the route follows them.
    private var latestPlaylists: [Playlist]? {
        if case .playlists(let items) = latest { return items }
        return nil
    }

    /// The latest artists delivered, if the route follows them.
    private var latestArtists: [Artist]? {
        if case .artists(let items) = latest { return items }
        return nil
    }

    /// The latest albums delivered, if the route follows them.
    private var latestAlbums: [Album]? {
        if case .albums(let items) = latest { return items }
        return nil
    }

    /// The latest songs delivered, if the route follows them.
    private var latestSongs: [Song]? {
        if case .songs(let items) = latest { return items }
        return nil
    }

}

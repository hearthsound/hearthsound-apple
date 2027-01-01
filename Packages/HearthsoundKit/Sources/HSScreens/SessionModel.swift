// SPDX-License-Identifier: MPL-2.0
// SessionModel: the signed-in session, its models, events, re-authentication and sign-out.
import Foundation
import HSEvents
import HSModel
import HSNativeAPI
import HSPlayback
import HSRestAPI
import HSStore
import HSTransport
import Observation

/// A live paged search list, held weakly so the session can forward changes.
private final class WeakSearchList {
    weak var value: SearchListModel?

    /// Holds one list weakly.
    ///
    /// - Parameter value: The list to hold.
    init(_ value: SearchListModel) {
        self.value = value
    }
}

/// A signed-in session: connection, models, events, re-authentication and sign-out.
@MainActor
@Observable
package final class SessionModel {
    /// The session's view of the server connection.
    package enum ConnectionStatus: Sendable, Equatable {
        /// Whether the server can be reached; the state until the first check answers.
        case checking
        /// The server is reachable.
        case online
        /// The device has no network connection.
        case offline
        /// The server did not answer.
        case unreachable
    }

    /// The signed-in account.
    package private(set) var account: Account
    /// The connection status line.
    package private(set) var connectionStatus: ConnectionStatus = .checking
    /// The sign-in sheet shown after an unauthorized answer.
    package private(set) var reauthentication: SignInModel?
    /// Whether the app must stop with an update message for the native API version.
    package private(set) var requiresUpdate = false
    /// Whether the session is ending, by signing out or by switching accounts.
    package private(set) var isSigningOut = false
    /// How many times songs were added to the queue with Play Next or Play Last, for the light haptic.
    package private(set) var queueAdditionCount = 0
    /// The playback controller.
    package let playback: PlaybackController
    /// The local library database.
    package let library: LibraryStore
    /// The songs played before, kept on the phone.
    package let songFiles: SongFiles
    /// The downloads of this account.
    package let downloads: DownloadManager
    /// The ids of every song with a file on the phone, downloaded or kept.
    package private(set) var onDevice: Set<String> = []
    /// The space kept songs may use, in bytes; zero is Off.
    package private(set) var songCacheLimit: Int64
    /// The space kept songs use now, or nil while it is being counted.
    package private(set) var songCacheUsed: Int64?
    /// The space downloads use now, or nil while it is being counted.
    package private(set) var downloadBytes: Int64?
    /// The space downloads may use, in bytes; zero is No Limit.
    package private(set) var downloadLimit: Int64
    /// The quality new downloads are saved at.
    package private(set) var downloadQuality: DownloadQuality
    /// Whether downloads may use cellular data.
    package private(set) var downloadCellular: Bool
    /// The refresher keeping the library database in step with the server.
    package let sync: LibrarySync
    /// The search model.
    package let search: SearchModel
    /// The latest live acquisition of each track, shared by all song rows.
    package let acquisitions: AcquisitionTracker
    /// The optimistic like, dislike, rating and library writes.
    package let actions: LibraryActions
    /// The Home shelves, layout and refreshes.
    package let home: HomeModel
    /// The station starts from menus and cards, with their failure marks.
    package let stations: StationsModel
    /// The Autoplay and artist-spacing settings.
    package let radioPreferences: RadioPreferencesModel
    /// The playlist writes: creating, filling and deleting playlists.
    package let playlists: PlaylistActions
    /// The lyrics of the current song.
    package let lyrics: LyricsModel
    /// The songs and albums the server is fetching.
    package let fetches: FetchesModel
    /// The connected services, their forms and their playlist schedules.
    package let services: ServicesModel
    /// A counter bumped after every debounced library change refresh.
    package private(set) var libraryRevision = 0
    /// A counter per entity id, bumped when the indexer stores more about it.
    package private(set) var entityRevisions: [String: Int] = [:]
    /// The stored opinion and library membership of each album and artist.
    package private(set) var entityStatuses: [String: EntityStatus] = [:]
    /// The artwork loader.
    package private(set) var artwork: ArtworkLoader
    /// Called after sign-out completes, with the revocation notice when one applies.
    package var onSignedOut: ((StatusMessage?) -> Void)?

    private let dependencies: AppDependencies
    private let http: HTTPClient
    private let trustPolicy: TrustPolicy
    private let accountStore: AccountStore
    private let imagesDirectory: URL
    private let coversDirectory: URL
    private let clientName: String
    private let keyName: String
    private var apiKey: String
    private let clock: any HSTiming
    private let log: HSLog
    private var native: NativeAPI
    private var rest: RestClient
    private var events: EventStream
    private var consumerTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var applyTask: Task<Void, Never>?
    private var entityStatusTask: Task<Void, Never>?
    private var onDeviceTask: Task<Void, Never>?
    private var refreshPending = false
    private var refreshed = false
    /// Whether a new key is being adopted, so a 401 of the old key is expected and opens nothing.
    private var isRenewingKey = false
    /// Whether a key was adopted in this session, so a 401 is checked against the current key first.
    private var hasAdoptedKey = false
    private var started = false
    private var downloadsStarted = false
    /// The latest network path the system reported.
    private var networkPath = NetworkPath(isSatisfied: true, isExpensive: false)
    /// Whether a connection check is asking the server right now.
    private var isCheckingConnection = false
    /// A counter raised whenever the path changes or the event stream connects, so an old check
    /// never overwrites a newer answer.
    private var connectionEpoch = 0
    /// Whether the event stream is connected, so that a change after a read is heard of.
    private var isConnected = false
    /// The content read that waits for the event stream, with its time limit.
    private var waitingRead: Task<Void, Never>?
    private var waitingReadIncludesRandom = false
    /// How long a content read waits for the event stream, in seconds.
    private static let connectionPatience: TimeInterval = 2
    private var searchLists: [WeakSearchList] = []
    /// The songs whose saved covers or lyrics still have to be stored or read again.
    private var pendingExtras: Set<String> = []

    /// Creates a session.
    ///
    /// - Parameters:
    ///   - account: The stored account.
    ///   - key: The account's API key.
    ///   - clientName: The Subsonic client name for this install.
    ///   - dependencies: The app's dependencies.
    ///   - http: The HTTP client.
    ///   - trustPolicy: The certificate policy.
    ///   - accountStore: The account store.
    ///   - clock: The timing clock for events, playback and deactivation.
    ///   - log: The package log.
    package init(
        account: Account,
        key: String,
        clientName: String,
        dependencies: AppDependencies,
        http: HTTPClient,
        trustPolicy: TrustPolicy,
        accountStore: AccountStore,
        clock: any HSTiming = SystemTiming(),
        log: HSLog = .live
    ) {
        self.account = account
        self.dependencies = dependencies
        self.http = http
        self.trustPolicy = trustPolicy
        self.apiKey = key
        self.accountStore = accountStore
        self.clientName = clientName
        self.keyName = dependencies.keyName
        self.clock = clock
        self.log = log

        let connection = ServerConnection(address: account.address, apiKey: key, clientName: clientName)
        let native = NativeAPI(connection: connection, http: http)
        self.native = native
        let mediaDirectory = MediaDirectory(
            accountID: account.id,
            cachesDirectory: dependencies.cachesDirectory
        )
        try? mediaDirectory.prepare()
        let library = LibraryStore(
            accountID: account.id,
            supportDirectory: dependencies.supportDirectory,
            log: log
        )
        self.library = library
        let rest = Self.makeRest(connection: connection, http: http, library: library)
        self.rest = rest
        let songFiles = SongFiles(
            accountID: account.id,
            cachesDirectory: dependencies.cachesDirectory,
            supportDirectory: dependencies.supportDirectory,
            library: library
        )
        self.songFiles = songFiles
        self.songCacheLimit = max(0, library.setting(Int64.self, key: SongFiles.limitKey) ?? SongFiles.defaultLimit)
        Task { await songFiles.prepare() }
        let transfers = dependencies.makeTransfers(account.id, songFiles.downloadsDirectory, trustPolicy)
        let downloadsDirectory = songFiles.downloadsDirectory
        let downloads = DownloadManager(
            library: library,
            files: songFiles,
            transfers: transfers,
            rest: rest,
            clock: clock,
            canDownload: account.canDownload,
            canAcquire: account.canAcquire,
            availableBytes: { DownloadManager.availableCapacity(at: downloadsDirectory) }
        )
        self.downloads = downloads
        self.downloadLimit = library.setting(Int64.self, key: DownloadManager.limitKey)
            ?? DownloadManager.defaultLimit
        self.downloadQuality = DownloadQuality(
            rawValue: library.setting(String.self, key: DownloadManager.qualityKey) ?? ""
        ) ?? .original
        self.downloadCellular = library.setting(Bool.self, key: DownloadManager.cellularKey) ?? false
        let playback = PlaybackController(
            engine: dependencies.engine,
            session: dependencies.session,
            media: dependencies.media,
            rest: rest,
            native: native,
            canAcquire: account.canAcquire,
            mediaDirectory: mediaDirectory,
            library: library,
            songFiles: songFiles,
            http: http,
            clock: clock
        )
        self.playback = playback
        playback.isWantedDownload = { [weak downloads] songID in
            downloads?.isWanted(songID) ?? false
        }
        playback.onDownloadOutdated = { [weak downloads] songID in
            downloads?.trackUpgraded(songID: songID)
        }
        let stations = StationsModel(playback: playback, clock: clock)
        self.stations = stations
        self.radioPreferences = RadioPreferencesModel(playback: playback, library: library, native: native)
        let imagesDirectory = dependencies.cachesDirectory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(account.id, isDirectory: true)
            .appendingPathComponent("images", isDirectory: true)
        self.imagesDirectory = imagesDirectory
        let coversDirectory = dependencies.supportDirectory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(account.id, isDirectory: true)
            .appendingPathComponent("covers", isDirectory: true)
        self.coversDirectory = coversDirectory
        let artwork = ArtworkLoader(
            fetch: { id, size in
                try await native.image(id: id, size: size)
            },
            directory: imagesDirectory,
            downloads: coversDirectory
        )
        self.artwork = artwork
        let search = SearchModel(
            native: native,
            playback: playback,
            canAcquire: account.canAcquire,
            clock: clock,
            log: log
        )
        self.search = search
        self.acquisitions = AcquisitionTracker()
        let actions = LibraryActions(rest: rest, store: library, clock: clock)
        self.actions = actions
        let sync = LibrarySync(native: native, rest: rest, store: library, clock: clock)
        self.sync = sync
        self.playlists = PlaylistActions(native: native, rest: rest, sync: sync)
        self.events = EventStream(connection: connection, http: http, clock: clock, log: log)
        let home = HomeModel(store: library, sync: sync, clock: clock)
        self.home = home
        let lyrics = LyricsModel(rest: rest)
        self.lyrics = lyrics
        let fetches = FetchesModel(native: native, rest: rest)
        self.fetches = fetches
        let services = ServicesModel(native: native, clock: clock)
        self.services = services
        services.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        lyrics.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        fetches.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        playback.onQueueMoved = { [weak self] current, next in
            self?.lyrics.moved(current: current?.id, ahead: next?.id)
        }
        playback.announceRestoredQueue()

        sync.onLibraryChanged = { [weak self] in
            guard let self else { return }
            self.libraryRevision += 1
            Task { await self.home.refresh(includingRandom: false) }
        }
        home.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        actions.onChange = { [weak self] change in
            self?.spread(change)
        }
        sync.unsettledIDs = { [weak actions] in actions?.unsettledIDs ?? [] }
        actions.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        playback.onSongRead = { [weak self] song in
            guard let self, self.actions.isSettled(song.id) else { return }
            guard let queued = self.playback.queue.songs.first(where: { $0.id == song.id }) else {
                return
            }
            if queued.feedback != song.feedback || queued.inLibrary != song.inLibrary {
                self.spread(EntityChange(id: song.id, feedback: song.feedback, inLibrary: song.inLibrary))
            }
        }

        playback.artworkProvider = { [weak self] id, size in
            guard let self else { return nil }
            return await self.artwork.image(for: id, size: size)
        }
        playback.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        stations.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        radioPreferences.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        playlists.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        downloads.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        sync.onSongsRead = { [weak self] collection, songs, isComplete in
            self?.downloads.received(collection, songs: songs, isComplete: isComplete)
        }
        sync.onPlaylistsRead = { [weak self] playlists in
            self?.downloads.playlistsRead(playlists)
        }
        downloads.readList = { [weak self] collection in
            guard let self else { return HSError.unavailable(after: nil) }
            return await self.refreshDownloadList(collection)
        }
        playlists.onChange = { [weak self] change in
            self?.spread(change)
        }
        playback.onPicked = { [weak self] source in
            self?.recordPicked(source)
        }
        search.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        sync.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        entityStatusTask = Task { [weak self] in
            let stream = library.entityStatuses()
            for await statuses in stream {
                guard !Task.isCancelled, let self else { return }
                self.entityStatuses = statuses
            }
        }
        onDeviceTask = Task { [weak self] in
            let stream = library.songIDsOnPhone()
            for await ids in stream {
                guard !Task.isCancelled, let self else { return }
                self.onDevice = ids
            }
        }
        playback.playability = Playability(
            canPlay: { [weak self] song in self?.canPlayNow(song) ?? false },
            isOnPhone: { [weak self] songID in self?.onDevice.contains(songID) ?? false },
            isServerReachable: { [weak self] in self?.isServerReachable ?? false }
        )
        playback.onServerLost = { [weak self] in
            self?.checkConnection()
        }
        search.canPlay = { [weak self] song in self?.canPlayNow(song) ?? false }
        search.waitingChanges = { [weak actions] in actions?.waitingChanges ?? [] }
        actions.markConfirmed = { [weak self] id, aspect, changedAt in
            guard let self else { return }
            try? await self.library.markSent(entityID: id, aspect: aspect, changedAt: changedAt)
            let library = self.library
            let sync = self.sync
            Task { @MainActor in
                await sync.whenReadsFinish {
                    try? await library.removePending(entityID: id, aspect: aspect, changedAt: changedAt)
                }
            }
        }
        actions.discardPending = { [weak self] id, aspect, changedAt in
            try? await self?.library.removePending(entityID: id, aspect: aspect, changedAt: changedAt)
        }
        downloads.onFinished = { [weak self] songID in
            self?.saveDownloadExtras(songID: songID)
            Task { [weak self] in await self?.refreshDownloadUsage() }
        }
        downloads.onRemoved = { [weak self] songIDs in
            self?.downloadsRemoved(songIDs)
            Task { [weak self] in await self?.refreshDownloadUsage() }
        }
        lyrics.stored = { [weak library] songID in
            library?.storedPage(StoredLyrics.self, key: .lyrics(songID))
        }
    }

    /// Saves the cover and lyrics of a finished download.
    ///
    /// - Parameter songID: The song's client id.
    private func saveDownloadExtras(songID: String) {
        Task { [weak self] in
            await self?.storeExtras(for: songID)
        }
    }

    /// Stores the covers and lyrics of one downloaded song, or remembers to try again at the
    /// next connection.
    ///
    /// - Parameter songID: The song's client id.
    private func storeExtras(for songID: String) async {
        guard !isSigningOut, downloads.isWanted(songID) else { return }
        guard let lookup = try? await rest.song(id: songID) else {
            pendingExtras.insert(songID)
            return
        }
        guard !isSigningOut, downloads.isWanted(songID) else { return }
        let song = lookup.song
        let holders = downloads.holders(of: songID)
        var coverIDs: Set<String> = [song.artworkID]
        for source in holders {
            switch source {
            case .album(let id):
                coverIDs.insert(id)
            case .playlist(let id):
                coverIDs.insert(id)
                if let playlist = library.storedPlaylists()?.first(where: { $0.id == id }) {
                    coverIDs.formUnion(playlist.covers)
                }
            default:
                break
            }
        }
        var coversSaved = true
        for id in coverIDs {
            let saved = await artwork.saveForDownload(id: id)
            guard !isSigningOut, downloads.isWanted(songID) else { return }
            if !saved { coversSaved = false }
        }
        guard coversSaved else {
            pendingExtras.insert(songID)
            return
        }
        do {
            let lyrics = try await rest.lyrics(id: songID)
            guard !isSigningOut, downloads.isWanted(songID) else { return }
            await library.replacePage(StoredLyrics(lyrics: lyrics), key: .lyrics(songID))
            pendingExtras.remove(songID)
        } catch {
            pendingExtras.insert(songID)
        }
    }

    /// Tries again to save the covers and lyrics of downloads that still lack a stored answer, as
    /// after a relaunch or a fetch that failed.
    private func retryPendingExtras() {
        let done = downloads.done
        let ids = pendingExtras.union(done).filter {
            library.storedPage(StoredLyrics.self, key: .lyrics($0)) == nil
        }
        guard !ids.isEmpty else { return }
        for songID in ids {
            Task { [weak self] in
                await self?.storeExtras(for: songID)
            }
        }
    }

    /// Removes the saved covers and lyrics of downloads whose files were removed.
    ///
    /// - Parameter songIDs: The removed songs' client ids.
    private func downloadsRemoved(_ songIDs: [String]) {
        Task { [weak self] in
            guard let self else { return }
            for songID in songIDs {
                self.pendingExtras.remove(songID)
                await self.library.removePage(.lyrics(songID))
            }
            await self.artwork.removeDownloads(except: self.downloadedCoverIDs())
        }
    }

    /// The cover ids the downloads still need: album and playlist ids, playlist mosaics and the
    /// artwork of wanted songs.
    ///
    /// - Returns: The cover ids to keep.
    private func downloadedCoverIDs() -> Set<String> {
        var ids: Set<String> = []
        let playlists = library.storedPlaylists() ?? []
        for (source, songIDs) in downloads.sources {
            switch source {
            case .album(let id):
                ids.insert(id)
            case .playlist(let id):
                ids.insert(id)
                if let playlist = playlists.first(where: { $0.id == id }) {
                    ids.formUnion(playlist.covers)
                }
            default:
                break
            }
            for song in library.songs(ids: songIDs) {
                ids.insert(song.artworkID)
            }
        }
        return ids
    }

    /// Refreshes one list at the server's request, for the download manager's album and single-song checks.
    ///
    /// - Parameter collection: The list to refresh.
    /// - Returns: The error, or nil on success.
    private func refreshDownloadList(_ collection: SongCollection) async -> HSError? {
        switch collection {
        case .album(let id):
            return await sync.refresh(.album(id))
        default:
            return await sync.refresh(.songs(collection))
        }
    }

    /// Builds a REST client for a connection, reading the cellular download setting when it builds a request.
    private static func makeRest(connection: ServerConnection, http: HTTPClient, library: LibraryStore) -> RestClient {
        var rest = RestClient(connection: connection, http: http)
        rest.allowsCellularDownloads = { [library] in
            library.setting(Bool.self, key: DownloadManager.cellularKey) ?? false
        }
        return rest
    }

    /// Starts the event stream and refreshes the account and server information.
    package func start() {
        guard !started else { return }
        started = true
        downloadsStarted = true
        downloads.launch()
        checkConnection()
        let events = self.events
        startTask = Task { [weak self] in
            guard let self else { return }
            await self.startEventConsumer()
            guard !Task.isCancelled else { return }
            await events.start()
        }
        playback.drainPendingPlays()
        startRefresh()
        Task { [weak self] in
            await self?.playback.restoreFromServer()
        }
        readContent(includingRandom: true)
    }

    /// Starts only the download work, for a background launch without a scene.
    package func startDownloads() {
        guard !downloadsStarted else { return }
        downloadsStarted = true
        downloads.launch()
    }

    /// Background refresh: reads the playlist list, the changed wanted playlists and Liked Songs,
    /// checks the songs being fetched, then hands over whatever can be transferred.
    package func refreshDownloads() async {
        await downloads.waitUntilReconciled()
        let playlistIDs = Set(downloads.sources.keys.compactMap { source -> String? in
            if case .playlist(let id) = source { return id }
            return nil
        })
        let liked = downloads.sources[.liked] != nil
        if !playlistIDs.isEmpty || liked {
            _ = await sync.refreshForDownloads(playlists: playlistIDs, liked: liked)
        }
        await downloads.refreshNow()
    }

    /// Whether the Fetches row is shown in Library: a build that can fetch, for an account that may or sees
    /// everyone's fetches.
    package var showsFetches: Bool {
        AcquisitionService.isAvailable && (account.canAcquire || account.isAdmin)
    }

    /// Whether the signed-in account owns a playlist and may change it.
    ///
    /// An unknown owner (empty, as before the first refresh after an update)
    /// owns nothing.
    ///
    /// - Parameter playlist: The playlist.
    /// - Returns: True when the playlist is the account's own.
    package func owns(_ playlist: Playlist) -> Bool {
        guard !playlist.owner.isEmpty else { return false }
        return playlist.owner.caseInsensitiveCompare(account.username) == .orderedSame
    }

    /// The rule for whether a song can start playing now: on the phone, before anything else;
    /// then without the server only a song on the phone; with the server a stored song, or a
    /// remote one when the account may ask the server to fetch it.
    package var playabilityRule: PlayabilityRule {
        PlayabilityRule(
            onDevice: onDevice,
            isReachable: isServerReachable,
            canAcquire: account.canAcquire && AcquisitionService.isAvailable
        )
    }

    /// Whether the server can be reached right now: online, or not yet told otherwise.
    package var isServerReachable: Bool {
        connectionStatus == .online || connectionStatus == .checking
    }

    /// Applies a connection status directly, for previews and tests of an offline screen.
    ///
    /// - Parameter status: The status to show.
    package func applyConnectionStatus(_ status: ConnectionStatus) {
        connectionStatus = status
    }

    /// Whether a song may start playback now.
    ///
    /// - Parameter song: The song to test.
    /// - Returns: True when the song may start playing now.
    package func canPlayNow(_ song: Song) -> Bool {
        playabilityRule.canPlay(song)
    }

    /// Reads a collection and plays it, or shuffles it.
    ///
    /// The songs are read from the server; when that fails the stored list is
    /// played instead. Play starts at the first playable song and leaves
    /// shuffle off; Shuffle starts a shuffled queue at a random stored song.
    ///
    /// - Parameters:
    ///   - collection: The collection to play.
    ///   - shuffled: Whether to start a shuffled queue.
    /// - Returns: Why nothing could be played, or nil on success.
    package func play(_ collection: SongCollection, shuffled: Bool) async -> HSError? {
        let generation = playback.pickGeneration
        let list: [Song]
        switch await songs(in: collection) {
        case .success(let read):
            list = read
        case .failure(let error):
            return error
        }
        // Something newer started while the songs loaded: leave its playback alone.
        guard playback.pickGeneration == generation else { return nil }
        guard !list.isEmpty else { return .notFound }
        if shuffled {
            guard list.contains(where: canPlayNow) else { return .notFound }
            playback.shuffle(list, source: collection.playSource(startingAt: nil))
        } else {
            guard let start = list.firstIndex(where: canPlayNow) else { return .notFound }
            playback.play(
                list,
                startingAt: start,
                shuffled: false,
                source: collection.playSource(startingAt: list[start])
            )
        }
        return nil
    }

    /// Adds the songs of a collection to the queue with Play Next or Play Last, skipping songs that cannot play.
    ///
    /// The caller shows the failure where Play Next or Play Last was tapped.
    ///
    /// - Parameters:
    ///   - collection: The collection to add.
    ///   - next: Whether the songs play next or last.
    /// - Returns: The error, or nil on success.
    package func enqueue(_ collection: SongCollection, next: Bool) async -> HSError? {
        let list: [Song]
        switch await songs(in: collection) {
        case .success(let read):
            list = read.filter(canPlayNow)
        case .failure(let error):
            return error
        }
        guard !list.isEmpty else { return .notFound }
        if next {
            playback.playNext(list)
        } else {
            playback.playLast(list)
        }
        queueAdditionCount += 1
        return nil
    }

    /// Adds one song to the queue with Play Next or Play Last.
    ///
    /// - Parameters:
    ///   - song: The song to add.
    ///   - next: Whether the song plays next or last.
    package func enqueue(_ song: Song, next: Bool) {
        if next {
            playback.playNext([song])
        } else {
            playback.playLast([song])
        }
        queueAdditionCount += 1
    }

    /// Reads the songs of a collection, falling back to the stored list when the server cannot answer.
    ///
    /// A refused key opens Sign In.
    ///
    /// - Parameter collection: The collection to read.
    /// - Returns: The songs, or an error when nothing is stored.
    private func songs(in collection: SongCollection) async -> Result<[Song], HSError> {
        if case .downloaded = collection {
            return .success(library.songs(in: collection) ?? [])
        }
        let stored = library.songs(in: collection)
        if !isServerReachable {
            guard let stored else {
                return .failure(connectionStatus == .offline ? .offline : .unreachable)
            }
            return .success(stored)
        }
        if let stored, stored.contains(where: { downloads.isWanted($0.id) }) {
            // A list with a download in it starts from the stored list without asking the server.
            return .success(stored)
        }
        do {
            return .success(try await native.songs(in: collection))
        } catch {
            if let mapped = error as? HSError, mapped == .unauthorized {
                openReauthentication()
            }
            let stored = library.songs(in: collection) ?? []
            return stored.isEmpty ? .failure(.notFound) : .success(stored)
        }
    }

    /// Creates the paged search list model of one kind and query.
    ///
    /// - Parameters:
    ///   - kind: The kind to list.
    ///   - query: The query text.
    /// - Returns: The list model, loaded through the session's current client.
    package func searchList(kind: SearchKind, query: String) -> SearchListModel {
        let model = SearchListModel(kind: kind, query: query) { [weak self] cursor in
            guard let self else { throw HSError.cancelled }
            do {
                return try await self.native.search(
                    query,
                    kinds: [kind],
                    limit: SearchListModel.pageSize,
                    cursor: cursor
                )
            } catch let error as HSError {
                if error == .unauthorized {
                    self.openReauthentication()
                }
                throw error
            }
        }
        model.waitingChanges = { [weak actions] in actions?.waitingChanges ?? [] }
        searchLists.removeAll { $0.value == nil }
        searchLists.append(WeakSearchList(model))
        return model
    }

    /// Applies one optimistic or restored entity change to every copy of the entity the session holds.
    ///
    /// - Parameter change: The change to apply.
    private func spread(_ change: EntityChange) {
        search.apply(change)
        searchLists.removeAll { $0.value == nil }
        for list in searchLists {
            list.value?.apply(change)
        }
        playback.apply(change)
        let previous = applyTask
        applyTask = Task { [weak self] in
            await previous?.value
            await self?.library.apply(change)
        }
    }

    /// Records a picked source in Recently Played and refreshes that list.
    private func recordPicked(_ source: PlaySource) {
        let encoded = Self.pickString(source)
        Task { [weak self] in
            guard let self else { return }
            try? await self.library.savePendingPick(source: encoded)
            await self.sendPendingPicks()
        }
    }

    /// Sends the stored picks oldest first, keeping the ones that must wait for the server.
    private func sendPendingPicks() async {
        guard let picks = try? library.pendingPicks(), !picks.isEmpty else { return }
        for pick in picks {
            guard let source = Self.pick(from: pick.source) else {
                try? await library.removePendingPick(id: pick.id)
                continue
            }
            do {
                try await native.recordRecent(source)
                try? await library.removePendingPick(id: pick.id)
            } catch let error as HSError {
                switch error {
                case .unauthorized:
                    openReauthentication()
                    return
                case .offline, .unreachable, .unavailable, .rateLimited:
                    return
                default:
                    try? await library.removePendingPick(id: pick.id)
                }
            } catch {
                return
            }
        }
        _ = await sync.refresh(.recent)
    }

    /// The stored words of one picked source.
    ///
    /// - Parameter source: The source.
    /// - Returns: The source's stored word.
    private static func pickString(_ source: PlaySource) -> String {
        switch source {
        case .playlist(let id): return "playlist:\(id)"
        case .album(let id): return "album:\(id)"
        case .artist(let id): return "artist:\(id)"
        case .track(let id): return "track:\(id)"
        case .station(let seed): return "station:\(seed.key)"
        }
    }

    /// The picked source of one stored word.
    ///
    /// - Parameter raw: The stored word.
    /// - Returns: The source, or nil when the word is not one this version knows.
    private static func pick(from raw: String) -> PlaySource? {
        guard let colon = raw.firstIndex(of: ":") else { return nil }
        let kind = String(raw[..<colon])
        let value = String(raw[raw.index(after: colon)...])
        switch kind {
        case "playlist": return .playlist(value)
        case "album": return .album(value)
        case "artist": return .artist(value)
        case "track": return .track(value)
        case "station":
            guard let seed = StationSeed(key: value) else { return nil }
            return .station(seed)
        default:
            return nil
        }
    }

    /// Every address of this server, in the order the app tries them.
    package var addresses: [ServerEndpoint] {
        account.addresses
    }

    /// The HTTP client, for the add-address sheet's probe.
    package var httpClient: HTTPClient {
        http
    }

    /// The certificate trust policy, for the add-address sheet.
    package var certificateTrust: TrustPolicy {
        trustPolicy
    }

    /// How local network privacy affected a host and port, for the add-address sheet.
    package var localNetworkAccess: @Sendable (String, Int) async -> LocalNetworkAccess {
        dependencies.localNetworkAccess
    }

    /// The Subsonic client name for this install.
    package var probeClientName: String {
        clientName
    }

    /// Whether an address answers with this account's user id.
    ///
    /// - Parameter address: The server address to ask.
    /// - Returns: True when the session endpoint answers with the account's user id.
    package func verifyUser(at address: URL) async -> Bool {
        let connection = ServerConnection(address: address, apiKey: apiKey, clientName: clientName)
        let native = NativeAPI(connection: connection, http: http)
        guard let user = try? await native.session() else { return false }
        return user.id == account.userID
    }

    /// Adds one address after checking that the same user answers there, then switches to the
    /// first address that answers.
    ///
    /// - Parameters:
    ///   - address: The new server address.
    ///   - pinnedKey: The pinned public key hash for it, when its certificate was trusted.
    /// - Returns: Why the address was not added, or nil when it was.
    package func addAddress(_ address: URL, pinnedKey: String?) async -> AddressAddError? {
        guard !account.addresses.contains(where: { $0.address == address }) else {
            return .duplicate
        }
        guard await verifyUser(at: address) else {
            return .differentServer
        }
        var updated = account
        updated.addresses.append(ServerEndpoint(address: address, pinnedKeySHA256: pinnedKey))
        await saveAccount(updated)
        await chooseActiveAddress()
        return nil
    }

    /// Reorders the addresses, then switches to the first address that answers.
    ///
    /// - Parameters:
    ///   - source: The moved rows.
    ///   - destination: Where they land.
    package func moveAddresses(fromOffsets source: IndexSet, toOffset destination: Int) async {
        var updated = account
        updated.addresses = Self.reordered(updated.addresses, moving: source, to: destination)
        await saveAccount(updated)
        await chooseActiveAddress()
    }

    /// Moves the rows at the given offsets to a new position.
    ///
    /// - Parameters:
    ///   - items: The list to reorder.
    ///   - source: The moved rows.
    ///   - destination: Where they land, counted before the move as in a list editor.
    /// - Returns: The reordered list.
    private static func reordered<Element>(
        _ items: [Element],
        moving source: IndexSet,
        to destination: Int
    ) -> [Element] {
        let moved = source.sorted().filter { items.indices.contains($0) }
        guard !moved.isEmpty else { return items }
        let adjusted = destination - moved.filter { $0 < destination }.count
        let picked = moved.map { items[$0] }
        var remaining = items
        for index in moved.reversed() {
            remaining.remove(at: index)
        }
        let place = min(max(adjusted, 0), remaining.count)
        remaining.insert(contentsOf: picked, at: place)
        return remaining
    }

    /// Deletes one address, keeping at least one, then switches to the first address that answers.
    ///
    /// - Parameter offsets: The removed row.
    package func deleteAddresses(at offsets: IndexSet) async {
        var updated = account
        let remaining = updated.addresses.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
        guard !remaining.isEmpty else { return }
        updated.addresses = remaining
        await saveAccount(updated)
        await chooseActiveAddress()
    }

    /// Saves an updated account.
    ///
    /// - Parameter updated: The account to store.
    private func saveAccount(_ updated: Account) async {
        guard !isSigningOut else { return }
        account = updated
        if let saved = try? await accountStore.save(updated, makeActive: false), !isSigningOut {
            account = saved
        }
    }

    /// Picks the first address that answers and switches the connection to it.
    private func chooseActiveAddress() async {
        guard !isSigningOut else { return }
        guard let chosen = await AddressChooser.choose(
            account.addresses,
            userID: account.userID,
            key: apiKey,
            http: http,
            clientName: clientName
        ) else {
            if !isSigningOut {
                connectionStatus = .unreachable
            }
            return
        }
        guard !isSigningOut else { return }
        if chosen.address != account.address {
            await switchAddress(to: chosen.address)
        }
        guard !isSigningOut else { return }
        connectionEpoch += 1
        connectionStatus = .online
    }

    /// Makes one of the account's addresses the active one and replaces the connection.
    ///
    /// - Parameter address: The address to use.
    private func switchAddress(to address: URL) async {
        guard !isSigningOut else { return }
        var updated = account
        updated.address = address
        await saveAccount(updated)
        guard !isSigningOut else { return }
        await replaceConnection(address: address, key: apiKey)
        guard !isSigningOut else { return }
        if reauthentication != nil {
            reauthentication?.cancel()
            reauthentication = nil
            openReauthentication()
        }
    }

    /// How many offline changes and counted plays have not reached the server.
    package func unsentCount() -> Int {
        let changes = (try? library.pendingChanges())?.filter { !$0.isSent }.count ?? 0
        return changes + library.pendingPlays().count
    }

    /// Tries to send waiting changes and plays for at most five seconds before sign-out.
    package func prepareSignOut() async {
        await actions.sendPending(timeout: 5)
        await playback.drainPendingPlaysAndWait(timeout: 5)
    }

    /// The scene became active: start the events, check the connection and reconnect at once.
    package func sceneBecameActive() {
        guard !isSigningOut, !requiresUpdate else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.events.start()
            await self.events.wake()
        }
        checkConnection()
        readContent(includingRandom: false)
        playback.refreshCurrentSong()
    }

    /// The network path changed: update the downloads, note a lost connection at once and
    /// reconnect when a connection is back.
    ///
    /// - Parameter path: The new path.
    package func networkChanged(_ path: NetworkPath) {
        networkPath = path
        connectionEpoch += 1
        downloads.networkChanged(path)
        if !path.isSatisfied {
            connectionStatus = .offline
            return
        }
        if started {
            sceneBecameActive()
        }
    }

    /// Checks whether the server answers, unless it is known to answer, for a pull to refresh.
    package func reconnectIfNeeded() async {
        guard connectionStatus != .online else { return }
        await checkConnectionNow()
    }

    /// Starts one connection check unless one is already running.
    ///
    /// The status is `.offline` at once when the path is down; otherwise the server is asked
    /// with a five second limit, and `.online` wakes the event stream when it is not connected.
    package func checkConnection() {
        guard !isSigningOut, !requiresUpdate else { return }
        guard networkPath.isSatisfied else {
            connectionStatus = .offline
            return
        }
        guard !isCheckingConnection else { return }
        Task { [weak self] in
            await self?.checkConnectionNow()
        }
    }

    /// Asks the server whether it answers and applies the answer to the connection status.
    private func checkConnectionNow() async {
        guard !isSigningOut, !requiresUpdate else { return }
        guard networkPath.isSatisfied else {
            connectionStatus = .offline
            return
        }
        guard !isCheckingConnection else { return }
        isCheckingConnection = true
        let epoch = connectionEpoch
        let address = account.address
        let http = self.http
        let addresses = account.addresses
        let apiKey = self.apiKey
        let userID = account.userID
        let clientName = self.clientName
        var chosen: ServerEndpoint?
        let outcome: ConnectionStatus
        if addresses.count > 1 {
            let picked = await AddressChooser.choose(
                addresses,
                userID: userID,
                key: apiKey,
                http: http,
                clientName: clientName
            )
            chosen = picked
            outcome = picked == nil ? .unreachable : .online
        } else {
            do {
                let identified = try await RestClient.identifyDetailed(address: address, http: http, timeout: 5)
                outcome = identified.type == "hearthsound" ? .online : .unreachable
            } catch let error as HSError {
                if error == .cancelled {
                    isCheckingConnection = false
                    return
                }
                outcome = error == .offline ? .offline : .unreachable
            } catch {
                outcome = .unreachable
            }
        }
        isCheckingConnection = false
        guard !isSigningOut, !requiresUpdate else { return }
        if epoch != connectionEpoch {
            // The path changed or the event stream connected meanwhile: this answer is stale.
            if networkPath.isSatisfied, connectionStatus != .online {
                checkConnection()
            }
            return
        }
        if let chosen, chosen.address != account.address {
            await switchAddress(to: chosen.address)
            guard !isSigningOut, !requiresUpdate else { return }
        }
        let wasOnline = connectionStatus == .online
        connectionStatus = outcome
        if outcome == .online, !wasOnline, !isConnected {
            Task { [weak self] in
                await self?.events.wake()
            }
        }
    }

    /// The scene entered the background: save the queue and position, and stop the events only when idle or failed.
    package func sceneEnteredBackground() {
        playback.flushSavedQueue()
        switch playback.phase {
        case .idle, .failed:
            isConnected = false
            Task { [weak self] in
                await self?.events.stop()
            }
        default:
            break
        }
    }

    /// Counts the space the kept songs use, for the account screen.
    package func refreshSongCacheUsage() async {
        songCacheUsed = nil
        let used = await songFiles.usedBytes()
        songCacheUsed = used
    }

    /// Counts the space the downloads use, for the Storage screen and the sign-out message.
    package func refreshDownloadUsage() async {
        downloadBytes = try? library.downloadBytes()
    }

    /// Changes the space downloads may use; lowering it deletes nothing.
    ///
    /// - Parameter limit: The limit in bytes; zero is No Limit.
    package func setDownloadLimit(_ limit: Int64) async {
        downloadLimit = max(0, limit)
        await library.setSetting(downloadLimit, key: DownloadManager.limitKey)
        downloads.settingsChanged()
    }

    /// Changes the quality new downloads are saved at.
    ///
    /// - Parameter quality: Original or Smaller.
    package func setDownloadQuality(_ quality: DownloadQuality) async {
        downloadQuality = quality
        await library.setSetting(quality.rawValue, key: DownloadManager.qualityKey)
        downloads.settingsChanged()
    }

    /// Changes whether downloads may use cellular data.
    ///
    /// - Parameter allowed: Whether cellular downloads are allowed.
    package func setDownloadCellular(_ allowed: Bool) async {
        downloadCellular = allowed
        await library.setSetting(allowed, key: DownloadManager.cellularKey)
        downloads.settingsChanged()
    }

    /// Removes every download: its sources, files, saved covers and lyrics.
    package func removeAllDownloads() async {
        await downloads.removeAll()
        await refreshDownloadUsage()
    }

    /// Changes the space kept songs may use, and counts what they use afterwards.
    ///
    /// - Parameter limit: The limit in bytes; zero is Off.
    package func setSongCacheLimit(_ limit: Int64) async {
        songCacheLimit = max(0, limit)
        await songFiles.setLimit(songCacheLimit)
        await refreshSongCacheUsage()
    }

    /// Dismisses the re-authentication sheet.
    package func cancelReauthentication() {
        reauthentication?.cancel()
        reauthentication = nil
    }

    /// Creates the model of the API Keys or App Passwords page for this session.
    ///
    /// The model asks for the session's current client and key at each request, so a page that stays
    /// open while the key changes goes on with the new one.
    ///
    /// - Parameter kind: Whether the page lists API keys or app passwords.
    /// - Returns: The page's model.
    package func credentialsModel(_ kind: CredentialKind) -> CredentialsModel {
        CredentialsModel(
            kind: kind,
            list: { [weak self] in
                guard let self else { throw HSError.cancelled }
                return try await self.native.credentials(kind)
            },
            create: { [weak self] name in
                guard let self else { throw HSError.cancelled }
                return try await self.native.createCredential(kind, name: name)
            },
            revoke: { [weak self] id in
                guard let self else { return }
                try await self.native.revokeCredential(kind, id: id)
            },
            onUnauthorized: { [weak self] in
                self?.openReauthentication()
            }
        )
    }

    /// Whether a credential is the key this device is signed in with.
    ///
    /// The key's id is compared first; a key whose id is unknown is recognized by the prefix of the key
    /// in use. An empty prefix matches nothing.
    ///
    /// - Parameter credential: The credential to check.
    /// - Returns: True when the credential is this device's own key.
    package func isOwnKey(_ credential: Credential) -> Bool {
        if let keyID = account.keyID, credential.id == keyID {
            return true
        }
        guard let prefix = credential.prefix, !prefix.isEmpty else { return false }
        return apiKey.hasPrefix(prefix)
    }

    /// Signs out: stops playback, revokes the key, and removes the key, account and media.
    ///
    /// Revoking the key is best effort; a failure does not block sign-out and
    /// reports the key that must be removed in the web client.
    package func signOut() async {
        guard !isSigningOut else { return }
        isSigningOut = true
        await services.close()
        await actions.sendPending(timeout: 5)
        await playback.drainPendingPlaysAndWait(timeout: 5)
        playback.shutdown()
        await endWork()
        await songFiles.removeAll()
        library.erase()
        songCacheUsed = nil
        onDevice = []

        let accountID = account.id
        let endpoints = account.addresses
        let keyID = account.keyID
        try? dependencies.secrets.removeSecret(for: accountID)
        try? await accountStore.remove(id: accountID)
        let media = MediaDirectory(
            accountID: accountID,
            cachesDirectory: dependencies.cachesDirectory
        )
        media.remove()
        await artwork.removeAll()

        var notice: StatusMessage?
        if let keyID, !keyID.isEmpty {
            do {
                try await native.revokeCredential(.apiKey, id: keyID)
            } catch let error as HSError {
                if error != .unauthorized && error != .notFound {
                    notice = .keyNotRevoked(keyName: keyName)
                }
            } catch {
                notice = .keyNotRevoked(keyName: keyName)
            }
        }
        let savedAccounts = await accountStore.accounts
        for endpoint in endpoints {
            let host = endpoint.address.host ?? ""
            let port = TrustPolicy.port(of: endpoint.address)
            let shared = savedAccounts.contains { other in
                other.addresses.contains {
                    $0.address.host == host && TrustPolicy.port(of: $0.address) == port
                }
            }
            if !shared {
                trustPolicy.removePin(host: host, port: port)
            }
        }
        playback.shutdown()
        onSignedOut?(notice)
    }

    /// Ends the session for switching accounts: stores waiting writes, ends playback and the models and closes the database.
    ///
    /// Everything stored for the account stays: library, downloads, queue, settings and key. Waiting likes,
    /// plays and picks go out when the account is active again.
    package func close() async {
        guard !isSigningOut else { return }
        isSigningOut = true
        await services.close()
        await actions.close()
        await playback.close()
        await endWork()
        await applyTask?.value
        library.close()
    }

    /// Stops the session's tasks, models, downloads and event stream.
    private func endWork() async {
        startTask?.cancel()
        startTask = nil
        waitingRead?.cancel()
        waitingRead = nil
        refreshTask?.cancel()
        refreshTask = nil
        consumerTask?.cancel()
        consumerTask = nil
        reauthentication?.cancel()
        reauthentication = nil
        stations.stop()
        radioPreferences.stop()
        lyrics.stop()
        fetches.stop()
        services.stop()
        sync.stop()
        home.stop()
        entityStatusTask?.cancel()
        entityStatusTask = nil
        onDeviceTask?.cancel()
        onDeviceTask = nil
        await downloads.stop()
        await events.finishSignals()
        await events.stop()
    }

    /// Starts consuming the event stream's signals.
    ///
    /// The stream is subscribed before it connects, so the connected and
    /// resync signals of the first connection are not lost while the consumer
    /// task is still starting.
    private func startEventConsumer() async {
        consumerTask?.cancel()
        let stream = events
        let signals = await stream.signals()
        consumerTask = Task { [weak self] in
            for await signal in signals {
                guard let self else { return }
                await self.handle(signal)
            }
        }
    }

    /// Reads the library, the Home shelves and the fetches, once the event stream is connected.
    ///
    /// A read before that could miss a change made in between, and would have to be repeated. When the stream cannot
    /// connect or takes too long, the content is read without it. Calls that arrive while one waits join it.
    ///
    /// - Parameter includingRandom: Whether the random shelves are drawn again.
    private func readContent(includingRandom: Bool) {
        guard !isSigningOut else { return }
        waitingReadIncludesRandom = waitingReadIncludesRandom || includingRandom
        if isConnected {
            readContentNow()
            return
        }
        guard waitingRead == nil else { return }
        let clock = self.clock
        waitingRead = Task { [weak self] in
            try? await clock.sleep(for: Self.connectionPatience)
            guard !Task.isCancelled else { return }
            self?.readContentNow()
        }
    }

    /// Reads the content at once, in place of a read that still waits.
    private func readContentNow() {
        waitingRead?.cancel()
        waitingRead = nil
        let includingRandom = waitingReadIncludesRandom
        waitingReadIncludesRandom = false
        sync.refreshAll()
        Task { [weak self] in
            await self?.fetches.refresh()
        }
        Task { [weak self] in
            await self?.home.refresh(includingRandom: includingRandom)
        }
        Task { [weak self] in
            await self?.radioPreferences.read()
        }
    }

    /// Handles one event stream signal.
    private func handle(_ signal: EventSignal) async {
        guard !isSigningOut else { return }
        switch signal {
        case .connected:
            connectionEpoch += 1
            connectionStatus = .online
            isConnected = true
            startRefresh()
            downloads.connected()
            retryPendingExtras()
            playback.drainPendingPlays()
            lyrics.reconnected()
            playback.resumeStation()
            Task { [weak self] in
                guard let self else { return }
                await self.actions.sendPending(timeout: 5)
                guard !self.isSigningOut, !self.requiresUpdate else { return }
                await self.sendPendingPicks()
                guard !self.isSigningOut, !self.requiresUpdate else { return }
                self.waitingRead?.cancel()
                self.waitingRead = nil
                self.readContentNow()
                await self.playback.restoreFromServer()
            }
        case .disconnected:
            isConnected = false
            if waitingRead != nil {
                readContentNow()
            }
            await checkConnectionNow()
        case .event(let event):
            acquisitions.apply(event)
            fetches.apply(event)
            downloads.apply(event)
            playback.apply(event)
            search.apply(event)
            searchLists.removeAll { $0.value == nil }
            for list in searchLists {
                list.value?.apply(event)
            }
            sync.apply(event)
            if case .trackAvailability(let songID, let availability) = event, availability.isStored {
                lyrics.forget(songID: songID)
            }
            if case .entityUpdated(let id, let kind) = event, kind == "album" || kind == "artist" {
                entityRevisions[id, default: 0] += 1
                home.entityUpdated()
            }
        case .resync:
            acquisitions.reset()
            playback.resync()
            search.resync()
            downloads.resync()
            libraryRevision += 1
            // On a new connection, its `connected` follows and reads the content.
            if isConnected {
                readContentNow()
            }
        case .unauthorized:
            requireReauthentication()
        }
    }

    /// Starts a server refresh unless one is running or already succeeded.
    private func startRefresh() {
        guard !refreshed, !isSigningOut else { return }
        guard refreshTask == nil else {
            refreshPending = true
            return
        }
        refreshPending = false
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshFromServer()
            self.refreshTask = nil
            if self.refreshPending, !self.refreshed, !self.isSigningOut {
                self.refreshPending = false
                self.startRefresh()
            }
        }
    }

    /// Reads the account and server information after launch.
    private func refreshFromServer() async {
        do {
            let user = try await native.session()
            guard !isSigningOut else { return }
            await apply(user: user)
            guard !isSigningOut else { return }
            // The session endpoint accepted the key, so paused downloads may go on with it.
            if !isRenewingKey {
                downloads.resume()
            }
            let info = try await native.systemInfo()
            guard !isSigningOut else { return }
            if info.version != account.serverVersion {
                var updated = account
                updated.setServerVersion(info.version)
                account = updated
                if let saved = try? await accountStore.save(updated, makeActive: false) {
                    guard !isSigningOut else { return }
                    account = saved
                }
            }
            refreshed = true
            if info.apiVersion != 1 {
                requiresUpdate = true
                await events.stop()
                playback.stop()
                return
            }
            connectionStatus = .online
        } catch let error as HSError {
            guard !isSigningOut else { return }
            handleStartError(error)
        } catch {
            guard !isSigningOut else { return }
            connectionStatus = .unreachable
        }
    }

    /// Applies refreshed permissions and profile fields from the session endpoint.
    private func apply(user: SignedInUser) async {
        var updated = account
        updated.apply(user: user)
        account = updated
        search.canAcquire = user.canAcquire
        playback.canAcquire = user.canAcquire
        downloads.canAcquire = user.canAcquire
        downloads.canDownload = user.canDownload
        if let saved = try? await accountStore.save(updated, makeActive: false), !isSigningOut {
            account = saved
        }
    }

    /// Maps a start-up error to the connection status or re-authentication.
    private func handleStartError(_ error: HSError) {
        switch error {
        case .unauthorized:
            requireReauthentication()
        case .unreachable, .untrustedCertificate:
            connectionStatus = .unreachable
        default:
            break
        }
    }

    /// Opens the Sign In sheet at once, for a 401 of the current key: the session, the event stream or a key check.
    private func requireReauthentication() {
        guard reauthentication == nil, !isSigningOut, !isRenewingKey else { return }
        presentReauthentication()
    }

    /// Opens the Sign In sheet, or checks the current key first once a key was adopted in this session.
    ///
    /// After a key was adopted, a 401 may be the late answer of a request sent with the old key, so the
    /// current key is asked first instead of showing a sign-in that is not needed.
    private func openReauthentication() {
        guard reauthentication == nil, !isSigningOut, !isRenewingKey else { return }
        if hasAdoptedKey {
            checkKey()
            return
        }
        presentReauthentication()
    }

    /// Asks the session endpoint whether the current key still works, after a 401 once a key was adopted.
    ///
    /// A 401 of the current key opens Sign In; any other answer refreshes the session as usual.
    private func checkKey() {
        guard !isSigningOut, !isRenewingKey else { return }
        refreshed = false
        startRefresh()
    }

    /// Builds the Sign In sheet with the server and username filled in.
    private func presentReauthentication() {
        let model = SignInModel(
            address: account.address,
            serverVersion: account.serverVersion,
            clientName: clientName,
            http: http,
            keyName: keyName,
            initialUsername: account.username
        )
        model.onSuccess = { [weak self] user, key, keyID in
            guard let self else { return }
            Task { await self.completeReauthentication(user: user, key: key, keyID: keyID) }
        }
        reauthentication = model
    }

    /// Replaces the key and restarts the clients and event stream after re-authentication.
    private func completeReauthentication(
        user: SignedInUser,
        key: String,
        keyID: String?
    ) async {
        let sheet = reauthentication
        guard !isSigningOut else {
            sheet?.discard(key: key, keyID: keyID)
            return
        }
        guard user.id == account.userID else {
            sheet?.discard(key: key, keyID: keyID)
            sheet?.fail(.differentUser(username: account.username))
            return
        }
        guard await adoptKey(user: user, key: key, keyID: keyID) else {
            guard !isSigningOut else {
                sheet?.discard(key: key, keyID: keyID)
                return
            }
            sheet?.discard(key: key, keyID: keyID)
            sheet?.fail(.keyNotSaved)
            return
        }
        reauthentication = nil
        downloads.resume()
    }

    /// Stores a new key for this device and reconnects the clients and the event stream with it.
    ///
    /// - Parameters:
    ///   - user: The signed-in user the key belongs to.
    ///   - key: The new API key.
    ///   - keyID: The new key's id, when known.
    /// - Returns: True when the key was stored and adopted; false when the Keychain refused it or the session ended.
    private func adoptKey(user: SignedInUser, key: String, keyID: String?) async -> Bool {
        guard !isSigningOut else { return false }
        do {
            try dependencies.secrets.setSecret(key, for: account.id)
        } catch {
            return false
        }
        var updated = account
        updated.apply(user: user)
        updated.replaceKeyID(keyID)
        account = updated
        apiKey = key
        search.canAcquire = user.canAcquire
        playback.canAcquire = user.canAcquire
        if let saved = try? await accountStore.save(updated, makeActive: false), !isSigningOut {
            account = saved
        }
        guard !isSigningOut else { return false }
        refreshed = false
        hasAdoptedKey = true
        downloads.canAcquire = user.canAcquire
        downloads.canDownload = user.canDownload
        await replaceConnection(address: account.address, key: key)
        return true
    }

    /// Changes the account's password and takes over a new key for this phone, keeping the music going.
    ///
    /// A wrong password disturbs nothing. Otherwise the old key is quieted first, so no request goes out
    /// with a key that is about to die, then the password is changed in a temporary web session and the
    /// new key is adopted. When no new key can be kept, Sign In opens and the result is `.signInNeeded`.
    ///
    /// - Parameters:
    ///   - current: The current password.
    ///   - new: The new password.
    /// - Returns: What happened.
    package func changePassword(current: String, new: String) async -> PasswordChangeResult {
        guard !isSigningOut, !isRenewingKey else { return .failed(.cancelled) }
        let service = SignInService(http: http)
        do {
            let result = try await service.changePassword(
                address: account.address,
                username: account.username,
                current: current,
                new: new,
                keyName: keyName,
                willChange: { [weak self] in
                    await self?.quietKeyForChange()
                }
            )
            let adopted = await adoptKey(user: result.0, key: result.key, keyID: result.keyID)
            isRenewingKey = false
            // Clearing the flag runs a playback recovery that was refused during the change, on the new connection.
            playback.isConnectionChanging = false
            if adopted {
                cancelReauthentication()
                downloads.resume()
                return .changed
            }
            // The Keychain refused the new key: revoke it and ask to sign in again.
            let connection = ServerConnection(address: account.address, apiKey: result.key, clientName: clientName)
            try? await NativeAPI(connection: connection, http: http).revokeCredential(.apiKey, id: result.keyID)
            if !isSigningOut {
                requireReauthentication()
            }
            return .signInNeeded
        } catch PasswordChangeError.changedWithoutKey {
            isRenewingKey = false
            playback.isConnectionChanging = false
            if !isSigningOut {
                requireReauthentication()
            }
            return .signInNeeded
        } catch PasswordChangeError.wrongPassword {
            recoverAfterFailedChange()
            return .wrongPassword
        } catch PasswordChangeError.notChanged(let error) {
            recoverAfterFailedChange()
            return .failed(error)
        } catch {
            recoverAfterFailedChange()
            return .failed(.unreachable)
        }
    }

    /// Quiets the old key while the password changes, so requests that would be refused wait for the new key.
    private func quietKeyForChange() async {
        isRenewingKey = true
        playback.isConnectionChanging = true
        await downloads.pause()
        await events.stop()
    }

    /// Ends a password change that produced no new key: the event stream goes on as before, and the
    /// current key is checked, because the change may have happened although the answer was lost.
    ///
    /// The downloads go on only when that check shows the key still works: with a dead key every
    /// transfer would be refused at once and use up the server's sign-in allowance.
    ///
    /// Does nothing when the change was refused before anything was quieted.
    private func recoverAfterFailedChange() {
        guard isRenewingKey || playback.isConnectionChanging else { return }
        isRenewingKey = false
        // Clearing the flag runs a playback recovery that was refused during the change, on the current connection.
        playback.isConnectionChanging = false
        let events = self.events
        Task { [weak self] in
            await events.start()
            guard let self, !self.isSigningOut, !self.isRenewingKey else { return }
            self.checkKey()
        }
    }

    /// Replaces the REST, native, playback and event-stream connection for an address and key.
    ///
    /// - Parameters:
    ///   - address: The server address to use.
    ///   - key: The account's API key.
    private func replaceConnection(address: URL, key: String) async {
        let previous = playback.isConnectionChanging
        playback.isConnectionChanging = true
        defer { playback.isConnectionChanging = previous }
        let newConnection = ServerConnection(address: address, apiKey: key, clientName: clientName)
        let newNative = NativeAPI(connection: newConnection, http: http)
        native = newNative
        let newRest = Self.makeRest(connection: newConnection, http: http, library: library)
        rest = newRest
        downloads.update(rest: newRest)
        sync.update(native: newNative, rest: newRest)
        actions.update(rest: newRest)
        lyrics.updateRest(newRest)
        fetches.update(native: newNative, rest: newRest)
        services.update(native: newNative)
        radioPreferences.update(native: newNative)
        playlists.update(native: newNative, rest: newRest)
        playback.updateConnection(newConnection)
        search.update(native: newNative, canAcquire: account.canAcquire)
        await artwork.update(fetch: { id, size in
            try await newNative.image(id: id, size: size)
        })
        consumerTask?.cancel()
        isConnected = false
        await events.finishSignals()
        await events.stop()
        guard !isSigningOut else { return }
        let newEvents = EventStream(connection: newConnection, http: http, clock: clock, log: log)
        events = newEvents
        await startEventConsumer()
        await newEvents.start()
    }
}

private extension Account {
    /// Applies refreshed profile fields and permissions.
    ///
    /// - Parameter user: The signed-in user from the session endpoint.
    mutating func apply(user: SignedInUser) {
        userID = user.id
        username = user.username
        displayName = user.displayName
        isAdmin = user.isAdmin
        canAcquire = user.canAcquire
        canDownload = user.canDownload
    }

    /// Replaces the key id, which may be nil for a pasted key.
    ///
    /// - Parameter newKeyID: The new key id.
    mutating func replaceKeyID(_ newKeyID: String?) {
        keyID = newKeyID
    }

    /// Sets another server version.
    ///
    /// - Parameter version: The server version.
    mutating func setServerVersion(_ version: ServerVersion) {
        serverVersion = version
    }
}

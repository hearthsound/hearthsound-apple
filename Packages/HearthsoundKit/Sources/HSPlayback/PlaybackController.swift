// SPDX-License-Identifier: MPL-2.0
// PlaybackController: the playback state machine, queue, acquisition and system surfaces.
import Foundation
import HSEvents
import HSNativeAPI
import HSModel
import HSRestAPI
import HSStore
import HSTransport
import Observation

/// The rules playback uses to decide whether a song can play now, whether it is on the phone and
/// whether the server can be reached. The session sets them; the defaults keep the plain rule.
package struct Playability {
    /// Whether a song may start playing now.
    package var canPlay: @MainActor (Song) -> Bool
    /// Whether a song's id has a file on the phone.
    package var isOnPhone: @MainActor (String) -> Bool
    /// Whether the server can be reached.
    package var isServerReachable: @MainActor () -> Bool

    /// Creates the rules.
    ///
    /// - Parameters:
    ///   - canPlay: Whether a song may start playing now.
    ///   - isOnPhone: Whether a song's id has a file on the phone.
    ///   - isServerReachable: Whether the server can be reached.
    package init(
        canPlay: @escaping @MainActor (Song) -> Bool,
        isOnPhone: @escaping @MainActor (String) -> Bool,
        isServerReachable: @escaping @MainActor () -> Bool
    ) {
        self.canPlay = canPlay
        self.isOnPhone = isOnPhone
        self.isServerReachable = isServerReachable
    }
}

/// The playback state machine, queue, acquisition flow and system surfaces.
///
/// The controller is created without a scene; the engine, audio session and
/// media publisher are injected, and every asynchronous result is tagged with
/// the play generation token of the song that asked for it.
@MainActor
@Observable
public final class PlaybackController: MediaCommandHandling {
    /// The phase of playback.
    public enum Phase: Sendable, Equatable {
        /// Nothing is loaded.
        case idle
        /// Looking up the song's stored file.
        case resolving
        /// Waiting for the server to acquire the song.
        case waiting(Acquisition)
        /// Loading audio and waiting for enough to play.
        case buffering
        /// Playing audio.
        case playing
        /// Paused.
        case paused
        /// Reloading after a stream failure.
        case recovering
        /// Waiting for a station to serve the songs after the current one.
        case findingSongs
        /// Failed for good.
        case failed(PlaybackFailure)
    }

    /// Why playback failed.
    public enum PlaybackFailure: Sendable, Equatable {
        /// Acquiring the song failed.
        case acquisition(reason: FailureReason?, detail: String?)
        /// Playing the song failed.
        case playback(HSError)
        /// Finding more songs of a station failed.
        case station(HSError)
    }

    /// One entry in the queue, with an id that is never reused so the same song can appear twice.
    public struct QueueEntry: Identifiable, Sendable, Equatable {
        /// The entry's id, unique in the queue and never reused.
        public let id: Int
        /// The song the entry plays.
        public var song: Song
        /// Whether the entry is a song of the station the player follows.
        public var isStation: Bool
        /// Whether a station entry has begun playing; hidden station entries
        /// wait at the end of the queue until they play.
        public var isRevealed: Bool

        /// Whether the entry is a station song that has not begun yet.
        public var isHidden: Bool {
            isStation && !isRevealed
        }

        /// Creates a queue entry.
        ///
        /// - Parameters:
        ///   - id: The entry's id.
        ///   - song: The song the entry plays.
        ///   - isStation: Whether the entry is a station song.
        ///   - isRevealed: Whether a station song has begun playing.
        public init(id: Int, song: Song, isStation: Bool = false, isRevealed: Bool = false) {
            self.id = id
            self.song = song
            self.isStation = isStation
            self.isRevealed = isRevealed
        }
    }

    /// The queue of songs and the current index.
    public struct Queue: Sendable, Equatable {
        /// The entries in order.
        public var entries: [QueueEntry]
        /// The index of the current entry, when there is one.
        public var currentIndex: Int?

        /// Creates a queue.
        ///
        /// - Parameters:
        ///   - entries: The entries in order.
        ///   - currentIndex: The index of the current entry, when there is one.
        public init(entries: [QueueEntry] = [], currentIndex: Int? = nil) {
            self.entries = entries
            self.currentIndex = currentIndex
        }

        /// The songs in order.
        public var songs: [Song] {
            entries.map(\.song)
        }

        /// The entry that plays, or nil when none does.
        public var currentEntry: QueueEntry? {
            guard let currentIndex, entries.indices.contains(currentIndex) else { return nil }
            return entries[currentIndex]
        }

        /// The song that plays, or nil when none does.
        public var current: Song? {
            currentEntry?.song
        }

        /// Whether the queue holds no entries.
        public var isEmpty: Bool {
            entries.isEmpty
        }

        /// How many entries are shown: the length without the hidden station
        /// entries at the end.
        public var visibleCount: Int {
            entries.lastIndex { !$0.isHidden }.map { $0 + 1 } ?? 0
        }
    }

    /// Where the current song came from.
    private enum Origin {
        case picked
        case advanced
    }

    /// What the retry timer should do when it fires.
    private enum RecoveryTarget {
        case current
        case growingFromStart
        case growingCheck
        case lookup
    }

    /// The queue of songs.
    public private(set) var queue = Queue()
    /// The playback phase.
    public private(set) var phase: Phase = .idle
    /// The current song position in seconds.
    public private(set) var position: TimeInterval = 0
    /// When the position was last set, so the elapsed time can be followed between position events.
    public private(set) var positionDate = Date()
    /// The current song's duration in seconds, when known.
    public private(set) var duration: TimeInterval?
    /// The received extent of a growing stream in seconds, when known.
    public private(set) var received: TimeInterval?
    /// The stored file of the current song, when its file is known; nil while a growing stream plays or no file is known yet.
    public private(set) var file: StoredFile?
    /// Whether the current song plays from the copy kept on the phone.
    package var isKept: Bool { currentKept != nil }
    /// Whether the current song plays from a growing stream that the server keeps fetching.
    public var isGrowingStream: Bool {
        currentDelivery == .growing
    }
    /// Whether playback is requested (as opposed to paused).
    public private(set) var isPlayRequested = false
    /// Whether the queue plays in shuffled order.
    public private(set) var isShuffled = false
    /// What plays at the end of a song.
    public private(set) var repeatMode: RepeatMode = .off
    /// The station the player follows, when one is active.
    public private(set) var station: StationSession?
    /// Why the last station request failed.
    public private(set) var stationProblem: HSError?
    /// The song picked while another plays, waiting to be fetched or failed.
    public private(set) var pendingPick: PendingPick?
    /// Whether the signed-in account may acquire remote songs.
    package var canAcquire: Bool

    /// Whether Autoplay is on: a queue that ends keeps playing with a station
    /// built from its last songs.
    public private(set) var isAutoplayOn = false

    /// Whether a station exists and the current entry is one of its songs.
    public var isStationPlaying: Bool {
        station != nil && queue.currentEntry?.isStation == true
    }

    /// The note shown under Playing Next for the station state.
    public enum StationNote: Sendable, Equatable {
        /// Waiting for the station to serve more songs.
        case finding
        /// The last request for more songs failed.
        case failed
        /// The station has no more songs and none is waiting.
        case exhausted
        /// A station plays; its songs appear in the queue as they play.
        case playing
        /// Autoplay is on and will keep playing similar songs after the queue.
        case autoplayReady
        /// Autoplay is on but starts only when Repeat is off.
        case autoplayNeedsRepeatOff
    }

    /// The queue note to show under the upcoming rows, the first that applies.
    public var stationNote: StationNote? {
        if case .findingSongs = phase { return .finding }
        if stationProblem != nil { return .failed }
        if let station {
            if station.isExhausted {
                let current = queue.currentIndex ?? -1
                let hidden = queue.entries.dropFirst(current + 1).contains(where: \.isHidden)
                if !hidden { return .exhausted }
            }
            return .playing
        }
        if isAutoplayOn {
            return repeatMode == .all ? .autoplayNeedsRepeatOff : .autoplayReady
        }
        return nil
    }

    /// Whether the player can still wait for station songs to arrive.
    private var canFindSongs: Bool {
        feeder.isRunning || (station.map { !$0.isExhausted } ?? false)
    }

    /// Whether a song can be played right now, by the session's rule.
    private func isPlayable(_ song: Song) -> Bool {
        playability.canPlay(song)
    }

    /// Called when the server's description of a song was read, for the current song or the prepared next song.
    package var onSongRead: ((Song) -> Void)?
    /// Called when the current song or the song after it changes, with both songs.
    package var onQueueMoved: ((_ current: Song?, _ next: Song?) -> Void)?
    /// Called when the server rejects the API key during playback work.
    package var onUnauthorized: (() -> Void)?
    /// Called when a lookup finds the server unreachable while playback moved on by itself.
    package var onServerLost: (() -> Void)?
    /// Whether the connection is being replaced to another address. A recovery error is kept
    /// without counting an attempt and runs when this turns false.
    package var isConnectionChanging = false {
        didSet {
            if oldValue && !isConnectionChanging {
                runStoredRecovery()
            }
        }
    }
    /// A recovery error stored while the connection was being replaced.
    private var storedRecovery: (error: HSError, token: Int, target: RecoveryTarget)?
    /// The rules for what can play now, with a plain default until the session sets them.
    package var playability = Playability(
        canPlay: { song in song.availability.isStored || AcquisitionService.isAvailable },
        isOnPhone: { _ in false },
        isServerReachable: { true }
    )
    /// Whether a song is wanted for download, so its acquisition must not be abandoned when playback skips it.
    package var isWantedDownload: (String) -> Bool = { _ in false }
    /// Called when a downloaded song was marked out of date because the server has a new file.
    package var onDownloadOutdated: ((String) -> Void)?
    /// Called when a picked queue starts, with where it came from.
    package var onPicked: ((PlaySource) -> Void)?
    /// Loads artwork bytes for a song id and pixel size.
    package var artworkProvider: (@Sendable (String, Int) async -> Data?)? {
        didSet { publishNowPlaying() }
    }

    private static let earlyEndTolerance: TimeInterval = 15
    /// How long before the end of the current song the next one is prepared.
    private static let prepareLead: TimeInterval = 30

    /// A better file of the current song that the engine moves over to.
    private struct BetterFile {
        /// The stored file.
        let file: StoredFile
        /// The source's delivery facts, taken over once the file is heard.
        let playable: PlayableSource
        /// What to add to a position in the old file to get the same moment in this one.
        let shift: TimeInterval
    }

    /// A song prepared to follow the current one in the engine.
    private struct PreparedSong {
        /// The token the prepared item carries in the engine.
        let token: Int
        /// The id of the queue entry the song was prepared for.
        let entryID: Int
        /// The song the item plays.
        let song: Song
        /// The stored file the source was built from.
        let file: StoredFile
        /// How the file is delivered.
        let delivery: Delivery
        /// The MIME type of the audio in the source.
        let contentType: String
        /// Whether a transcode is limited to stereo channels.
        let limitsToStereo: Bool
        /// The kept copy the source reads, when it reads one.
        let kept: KeptSong?

        /// Whether the source reads a kept copy.
        var isKept: Bool { kept != nil }
    }

    /// One song's source built from its stored file, or from the copy kept on the phone.
    private struct PlayableSource {
        /// The source handed to the engine.
        let source: any ByteSource
        /// The MIME type of the audio in the source.
        let contentType: String
        /// The song position at which the source begins.
        let timeBase: TimeInterval
        /// The position the engine starts at within the source.
        let offset: TimeInterval
        /// How the file is delivered.
        let delivery: Delivery
        /// Whether a transcode is limited to stereo channels.
        let limitsToStereo: Bool
        /// The connection revision the source was built for.
        let revision: Int
        /// The kept copy the source reads, when it reads one.
        let kept: KeptSong?

        /// Whether the source reads a kept copy.
        var isKept: Bool { kept != nil }
    }

    private let engine: any AudioEngine
    private let session: any AudioSessionControlling
    private let media: any SystemMediaPublishing
    private var rest: RestClient
    private var native: NativeAPI
    private let feeder: StationFeeder
    private let mediaDirectory: MediaDirectory
    private let library: LibraryStore
    private let songFiles: SongFiles
    private let queueKeeper: QueueKeeper
    private let http: HTTPClient
    private let clock: any HSTiming
    private let acquisition: AcquisitionService
    private let pendingAcquisition: AcquisitionService
    private let reporter: PlayReporter
    private let shuffleOrder: @Sendable ([Int]) -> [Int]

    /// Where a pending pick starts when its song is playable.
    private enum PendingPlan {
        /// Jump to this queue entry.
        case queue(entryID: Int)
        /// Start a new queue at this position in the given songs.
        case newQueue(songs: [Song], originalIndex: Int, shuffled: Bool, source: PlaySource?)
    }

    /// The order shuffle replaced while it is on; nil without shuffle.
    private var unshuffled: [QueueEntry]?
    private var nextEntryID = 0
    private var pendingPlan: PendingPlan?
    package private(set) var pickGeneration = 0
    private var stationStartTask: Task<Result<StartedStation, HSError>, Never>?
    /// The queue entry Autoplay found nothing for, so it is not asked again.
    private var autoplayFailedFor: Int?
    private var commandRevision = 0
    private var startReadyMode: AcquisitionService.Mode?

    private var connectionRevision = 0
    private var sourceRevision = 0
    private var token = 0
    private var issuedTokens = 0
    private var currentSong: Song?
    /// Where the current song resumes from, while the restored queue has not played yet.
    private var resumePosition: TimeInterval?
    /// The queue entry the resume position belongs to.
    private var resumeEntryID: Int?
    /// Whether the server's saved queue was read already.
    private var serverQueueChecked = false
    /// Whether the server's saved queue is being read now.
    private var serverQueueFetching = false
    private var currentDelivery: Delivery?
    private var limitsToStereo = false
    private var currentContentType: String?
    private var currentAcquisitionRetry = false
    private var origin: Origin = .picked
    private var skippedCount = 0
    private var streamRetryAttempts = 0
    private var streamRetryPosition: TimeInterval = 0
    private var rawFallbackUsed = false
    private var sessionActive = false
    private var wasPlayingBeforeInterruption = false
    private var prepared: PreparedSong?
    private var preparingEntryID: Int?
    private var prepareTask: Task<Void, Never>?
    private var withdrawnToken: Int?
    private var refusedEntryID: Int?
    private var engineChain: Task<Void, Never>?
    private var resolveTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var growingTask: Task<Void, Never>?
    private var betterFile: BetterFile?
    private var betterFileTask: Task<Void, Never>?
    /// The kept copy the current song plays from, when it plays from one.
    private var currentKept: KeptSong?
    /// Looks the kept copy up against the server once, beside playback.
    private var keptCheckTask: Task<Void, Never>?
    /// The stored file the loaded audio was built from, when it was built from one.
    private var loadedFile: StoredFile?
    /// How many better files were taken over, to tell a seek that switched files.
    private var adoptedFiles = 0
    /// Whether the next reported position must reach Now Playing, because the position jumped at a switch.
    private var awaitsPositionPublish = false
    private var acquisitionTask: Task<Void, Never>?
    private var deactivationTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var sessionTask: Task<Void, Never>?
    private var settingsTask: Task<Void, Never>?

    /// Creates a playback controller.
    ///
    /// - Parameters:
    ///   - engine: The audio engine.
    ///   - session: The audio session controller.
    ///   - media: The Now Playing publisher.
    ///   - rest: The REST client for song lookup and stream requests.
    ///   - native: The native API client for radio requests.
    ///   - canAcquire: Whether the signed-in account may acquire remote songs.
    ///   - mediaDirectory: The cache directory for fetched audio files.
    ///   - library: The library store holding pending plays and player settings.
    ///   - songFiles: The songs kept on the phone for offline playing.
    ///   - http: The HTTP client for streaming sources.
    ///   - clock: The clock for retries and deactivation.
    ///   - now: The wall clock for play start times.
    ///   - shuffle: Shuffles a list of queue indices; injectable for tests.
    package init(
        engine: any AudioEngine,
        session: any AudioSessionControlling,
        media: any SystemMediaPublishing,
        rest: RestClient,
        native: NativeAPI,
        canAcquire: Bool,
        mediaDirectory: MediaDirectory,
        library: LibraryStore,
        songFiles: SongFiles,
        http: HTTPClient,
        clock: any HSTiming = SystemTiming(),
        now: @escaping @Sendable () -> Date = { Date() },
        shuffle: @escaping @Sendable ([Int]) -> [Int] = { $0.shuffled() }
    ) {
        self.engine = engine
        self.session = session
        self.media = media
        self.rest = rest
        self.native = native
        self.feeder = StationFeeder(native: native)
        self.canAcquire = canAcquire
        self.mediaDirectory = mediaDirectory
        self.library = library
        self.songFiles = songFiles
        self.queueKeeper = QueueKeeper(library: library, rest: rest, clock: clock)
        self.http = http
        self.clock = clock
        self.shuffleOrder = shuffle
        self.acquisition = AcquisitionService(rest: rest, clock: clock)
        self.pendingAcquisition = AcquisitionService(rest: rest, clock: clock)
        self.reporter = PlayReporter(rest: rest, store: library, clock: clock, now: now)
        let settings = library.playerSettings()
        self.isShuffled = settings.isShuffled
        self.repeatMode = settings.repeatMode
        self.playability.canPlay = { [weak self] song in
            if song.availability.isStored { return true }
            guard let self else { return false }
            return self.canAcquire && AcquisitionService.isAvailable
        }

        self.acquisition.onChange = { [weak self] status in
            self?.acquisitionChanged(status)
        }
        self.acquisition.onUnauthorized = { [weak self] in
            self?.onUnauthorized?()
        }
        self.acquisition.onAbandoned = { [weak self] acquisitionID, songID in
            self?.abandonAcquisition(acquisitionID, songID: songID)
        }
        self.pendingAcquisition.onChange = { [weak self] status in
            self?.pendingAcquisitionChanged(status)
        }
        self.pendingAcquisition.onUnauthorized = { [weak self] in
            self?.onUnauthorized?()
        }
        self.pendingAcquisition.onAbandoned = { [weak self] acquisitionID, songID in
            self?.abandonAcquisition(acquisitionID, songID: songID)
        }
        media.commands = self
        startEventLoops()
        restore()
    }

    // MARK: - Public controls

    /// Starts a new queue at an index.
    ///
    /// - Parameters:
    ///   - songs: The songs to queue.
    ///   - startingAt: The index of the first song, clamped to the queue.
    ///   - shuffled: Whether to shuffle the queue; nil keeps the current setting.
    ///   - source: Where the queue came from, for Recently Played.
    public func play(
        _ songs: [Song],
        startingAt: Int,
        shuffled: Bool? = nil,
        source: PlaySource? = nil
    ) {
        guard !songs.isEmpty else { return }
        bumpPickGeneration()
        startQueue(songs, startingAt: startingAt, shuffled: shuffled, source: source, readyMode: nil)
        dropPendingPick()
    }

    /// Starts a shuffled queue at a random song.
    ///
    /// The first song is drawn from the stored songs, or from every song when
    /// none is stored.
    ///
    /// - Parameters:
    ///   - songs: The songs to queue.
    ///   - source: Where the queue came from, for Recently Played.
    package func shuffle(_ songs: [Song], source: PlaySource?) {
        guard !songs.isEmpty else { return }
        guard let start = shuffleStart(in: songs) else { return }
        play(songs, startingAt: start, shuffled: true, source: source)
    }

    /// The song a shuffled queue starts at.
    ///
    /// Without the server it is a random song on the phone, or none when no song is on the phone.
    /// With the server it is a random stored or on-phone song, or a random song of the list when
    /// none is stored.
    ///
    /// - Parameter songs: The songs to draw from.
    /// - Returns: The drawn index, or nil when no song may play.
    package func shuffleStart(in songs: [Song]) -> Int? {
        guard !songs.isEmpty else { return nil }
        let pool: [Int]
        if !playability.isServerReachable() {
            pool = songs.indices.filter { playability.isOnPhone(songs[$0].id) }
        } else {
            let stored = songs.indices.filter {
                songs[$0].availability.isStored || playability.isOnPhone(songs[$0].id)
            }
            pool = stored.isEmpty ? Array(songs.indices) : stored
        }
        return pool.randomElement()
    }

    /// The entry that follows the given one, by the server's order or the next song on the phone.
    ///
    /// - Parameter index: The current entry's index; -1 before the first entry.
    /// - Returns: The next entry's index, or nil when none follows.
    private func nextIndex(after index: Int) -> Int? {
        let entries = queue.entries
        let from = min(max(index + 1, 0), entries.count)
        guard from < entries.count else { return nil }
        if playability.isServerReachable() { return from }
        return entries.indices.dropFirst(from).first { playability.canPlay(entries[$0].song) }
    }

    /// Starts a queue, applying shuffle, reporting the pick and starting its song.
    private func startQueue(
        _ songs: [Song],
        startingAt: Int,
        shuffled: Bool?,
        source: PlaySource?,
        readyMode: AcquisitionService.Mode?
    ) {
        endStation()
        autoplayFailedFor = nil
        if let shuffled, shuffled != isShuffled {
            isShuffled = shuffled
            savePlayerSettings()
        }
        let index = min(max(startingAt, 0), songs.count - 1)
        let entries = makeEntries(songs)
        if shuffled ?? isShuffled {
            unshuffled = entries
            let rest = entries.indices.filter { $0 != index }
            let shuffledRest = shuffleOrder(Array(rest)).map { entries[$0] }
            queue = Queue(entries: [entries[index]] + shuffledRest, currentIndex: 0)
        } else {
            unshuffled = nil
            queue = Queue(entries: entries, currentIndex: index)
        }
        origin = .picked
        skippedCount = 0
        isPlayRequested = true
        if let source {
            onPicked?(source)
        }
        startCurrentSong(acquisitionRetry: false, readyMode: readyMode)
    }

    // MARK: - Shuffle, repeat and picks

    /// Turns shuffle on or off, keeping the current song playing.
    ///
    /// Turning it on puts the current song first and shuffles the rest;
    /// turning it off restores the original order with the same song playing.
    ///
    /// - Parameter isShuffled: Whether the queue plays shuffled.
    public func setShuffle(_ isShuffled: Bool) {
        if isShuffled, isStationPlaying {
            refuseCommand()
            return
        }
        guard isShuffled != self.isShuffled else { return }
        self.isShuffled = isShuffled
        reshuffleQueue()
        savePlayerSettings()
        publishNowPlaying()
        queueChanged()
    }

    /// Whether shuffle can be turned on now: refused during a station.
    public var allowsShuffle: Bool {
        !isStationPlaying
    }

    /// Whether Repeat All can be turned on now: refused during a listener's
    /// station or while a station entry plays.
    public var allowsRepeatAll: Bool {
        if isStationPlaying { return false }
        return station?.seed == nil
    }

    /// Changes what plays at the end of a song.
    ///
    /// - Parameter repeatMode: The new repeat mode.
    public func setRepeatMode(_ repeatMode: RepeatMode) {
        if repeatMode == .all, !allowsRepeatAll {
            refuseCommand()
            return
        }
        guard repeatMode != self.repeatMode else { return }
        self.repeatMode = repeatMode
        savePlayerSettings()
        if repeatMode == .all {
            endAutoplay()
        }
        publishNowPlaying()
        upcomingChanged()
        maintainStation()
    }

    /// Applies the stored Autoplay choice at launch without writing it back.
    ///
    /// - Parameter isAutoplayOn: Whether Autoplay is on.
    package func applyAutoplay(_ isAutoplayOn: Bool) {
        self.isAutoplayOn = isAutoplayOn
    }

    /// Turns Autoplay on or off.
    ///
    /// Turning it on prepares a station for a queue at its end; turning it off
    /// removes the songs of an Autoplay station and ends it. A listener's own
    /// station is never touched, and the playing song goes on.
    ///
    /// - Parameter isAutoplayOn: Whether Autoplay is on.
    public func setAutoplay(_ isAutoplayOn: Bool) {
        guard isAutoplayOn != self.isAutoplayOn else { return }
        self.isAutoplayOn = isAutoplayOn
        if isAutoplayOn {
            autoplayFailedFor = nil
            maintainStation()
        } else {
            endAutoplay()
        }
    }

    /// Steps to the next repeat mode, skipping Repeat All when it is not allowed.
    ///
    /// The cycle is off, all, one with Repeat All, and off, one without it.
    public func cycleRepeatMode() {
        let next: RepeatMode
        switch repeatMode {
        case .off: next = allowsRepeatAll ? .all : .one
        case .all: next = .one
        case .one: next = .off
        }
        setRepeatMode(next)
    }

    /// Publishes the Now Playing state with a raised command revision so the
    /// system's buttons go back after a refused command.
    private func refuseCommand() {
        commandRevision += 1
        publishNowPlaying()
    }

    /// Picks a new queue while keeping whatever plays.
    ///
    /// A stored song starts at once. A song without a stored file is fetched in
    /// the background and starts when playable, leaving the playing song alone
    /// until then.
    ///
    /// - Parameters:
    ///   - songs: The songs to queue.
    ///   - startingAt: The index of the picked song.
    ///   - shuffled: Whether the queue plays shuffled.
    ///   - source: Where the pick came from, for Recently Played.
    /// - Returns: What happened to the pick.
    package func pick(
        _ songs: [Song],
        startingAt: Int,
        shuffled: Bool,
        source: PlaySource?
    ) async -> PickOutcome {
        guard !songs.isEmpty else {
            return .failed(.playback(.invalid(detail: nil)))
        }
        let index = min(max(startingAt, 0), songs.count - 1)
        let target = songs[index]
        let plan = PendingPlan.newQueue(songs: songs, originalIndex: index, shuffled: shuffled, source: source)
        if retargetWaitingPick(songID: target.id, plan: plan) {
            return .fetching
        }
        let retry = pendingPick?.songID == target.id && (pendingPick?.isFailed ?? false)
        bumpPickGeneration()
        let generation = pickGeneration
        if !isBusy {
            startQueue(songs, startingAt: index, shuffled: shuffled, source: source, readyMode: nil)
            dropPendingPick()
            return .started
        }
        dropPendingPick()
        // A song kept on the phone starts at once, as a stored one does.
        if await songFiles.kept(songID: target.id) != nil {
            guard generation == pickGeneration else { return .replaced }
            startQueue(songs, startingAt: index, shuffled: shuffled, source: source, readyMode: nil)
            return .started
        }
        guard generation == pickGeneration else { return .replaced }
        do {
            let lookup = try await rest.song(id: target.id)
            guard generation == pickGeneration else { return .replaced }
            if lookup?.file != nil || phase == .idle {
                startQueue(songs, startingAt: index, shuffled: shuffled, source: source, readyMode: nil)
                return .started
            }
        } catch let error as HSError {
            guard generation == pickGeneration else { return .replaced }
            return failedLookup(error, songID: target.id)
        } catch {
            guard generation == pickGeneration else { return .replaced }
            return failedLookup(.unreachable, songID: target.id)
        }
        return beginPendingPick(plan: plan, songID: target.id, retry: retry)
    }

    /// Picks one song already in the queue and jumps to it.
    ///
    /// The pick is remembered by the queue entry's id, so shuffling or
    /// editing the queue while it is fetched does not change which song was
    /// picked.
    ///
    /// - Parameter queueIndex: The song's index in the current queue order.
    /// - Returns: What happened to the pick.
    package func pick(queueIndex: Int) async -> PickOutcome {
        guard queue.entries.indices.contains(queueIndex) else {
            return .failed(.playback(.notFound))
        }
        let entry = queue.entries[queueIndex]
        let target = entry.song
        let plan = PendingPlan.queue(entryID: entry.id)
        if retargetWaitingPick(songID: target.id, plan: plan) {
            return .fetching
        }
        let retry = pendingPick?.songID == target.id && (pendingPick?.isFailed ?? false)
        bumpPickGeneration()
        let generation = pickGeneration
        if !isBusy {
            jumpToQueueIndex(queueIndex, readyMode: nil)
            dropPendingPick()
            return .started
        }
        dropPendingPick()
        if await songFiles.kept(songID: target.id) != nil {
            guard generation == pickGeneration else { return .replaced }
            guard let index = index(ofEntry: entry.id) else { return .replaced }
            jumpToQueueIndex(index, readyMode: nil)
            return .started
        }
        guard generation == pickGeneration else { return .replaced }
        do {
            let lookup = try await rest.song(id: target.id)
            guard generation == pickGeneration else { return .replaced }
            if lookup?.file != nil || phase == .idle {
                guard let index = index(ofEntry: entry.id) else { return .replaced }
                jumpToQueueIndex(index, readyMode: nil)
                return .started
            }
        } catch let error as HSError {
            guard generation == pickGeneration else { return .replaced }
            return failedLookup(error, songID: target.id)
        } catch {
            guard generation == pickGeneration else { return .replaced }
            return failedLookup(.unreachable, songID: target.id)
        }
        guard index(ofEntry: entry.id) != nil else { return .replaced }
        return beginPendingPick(plan: plan, songID: target.id, retry: retry)
    }

    /// Records a failed lookup as the pending pick's failure.
    private func failedLookup(_ error: HSError, songID: String) -> PickOutcome {
        if error == .unauthorized {
            onUnauthorized?()
        }
        let failure = PlaybackFailure.playback(error)
        pendingPick = PendingPick(songID: songID, state: .failed(failure))
        pendingPlan = nil
        return .failed(failure)
    }

    /// Starts fetching a pick in the background, or fails without permission.
    private func beginPendingPick(plan: PendingPlan, songID: String, retry: Bool) -> PickOutcome {
        guard canAcquire, AcquisitionService.isAvailable else {
            let failure = PlaybackFailure.acquisition(reason: .permissionDenied, detail: nil)
            pendingPick = PendingPick(songID: songID, state: .failed(failure))
            pendingPlan = nil
            return .failed(failure)
        }
        pendingPlan = plan
        pendingPick = PendingPick(
            songID: songID,
            state: .waiting(Acquisition(id: "", targetID: songID, state: .searching))
        )
        pendingAcquisition.request(id: songID, retry: retry)
        return .fetching
    }

    /// Drops the pending pick and releases the acquisition following it.
    private func dropPendingPick() {
        pendingPick = nil
        pendingPlan = nil
        pendingAcquisition.leave()
    }

    /// Points a waiting pick of the same song at a newer plan without restarting its fetch.
    ///
    /// - Parameters:
    ///   - songID: The song the new pick asks for.
    ///   - plan: Where the new pick would start the song once it is playable.
    /// - Returns: Whether a waiting pick of that song was retargeted.
    private func retargetWaitingPick(songID: String, plan: PendingPlan) -> Bool {
        guard isBusy, let pick = pendingPick, pick.songID == songID, !pick.isFailed else {
            return false
        }
        pendingPlan = plan
        cancelStationStart()
        return true
    }

    /// Whether a song is being prepared or plays right now.
    private var isBusy: Bool {
        switch phase {
        case .idle, .failed, .paused, .findingSongs:
            return false
        case .resolving, .waiting, .buffering, .playing, .recovering:
            return true
        }
    }

    /// Reacts to the pending acquisition service's status.
    private func pendingAcquisitionChanged(_ status: AcquisitionService.Status) {
        switch status {
        case .idle:
            break
        case .waiting(let acquisition):
            guard let pick = pendingPick, pick.songID == acquisition.targetID else { return }
            pendingPick = PendingPick(songID: pick.songID, state: .waiting(acquisition))
        case .ready(let songID, let mode):
            guard let pick = pendingPick, pick.songID == songID else { return }
            startPendingPick(mode: mode)
        case .failed(let songID, let reason, let detail):
            guard let pick = pendingPick, pick.songID == songID else { return }
            pendingPick = PendingPick(
                songID: pick.songID,
                state: .failed(.acquisition(reason: reason, detail: detail))
            )
        case .unauthorized(let songID):
            guard let pick = pendingPick, pick.songID == songID else { return }
            pendingPick = PendingPick(songID: pick.songID, state: .failed(.playback(.unauthorized)))
        }
    }

    /// Starts the pending pick once its song is playable.
    ///
    /// A nil mode resolves the song again and requests it if it still has no
    /// stored file; the server joins a request for a song it is already fetching.
    ///
    /// - Parameter mode: How the song became playable, or nil to ask again.
    private func startPendingPick(mode: AcquisitionService.Mode?) {
        guard let plan = pendingPlan else { return }
        pendingPick = nil
        pendingPlan = nil
        pendingAcquisition.clear()
        switch plan {
        case .queue(let entryID):
            guard let index = index(ofEntry: entryID) else { return }
            jumpToQueueIndex(index, readyMode: mode)
        case .newQueue(let songs, let originalIndex, let shuffled, let source):
            startQueue(songs, startingAt: originalIndex, shuffled: shuffled, source: source, readyMode: mode)
        }
    }

    /// Starts the pick that is still being fetched, once nothing else is left to play.
    ///
    /// - Returns: Whether a waiting pick was started.
    private func startWaitingPick() -> Bool {
        guard let pick = pendingPick, !pick.isFailed else { return false }
        startPendingPick(mode: nil)
        return true
    }

    /// Jumps to a song in the current queue and starts it.
    private func jumpToQueueIndex(_ index: Int, readyMode: AcquisitionService.Mode?) {
        guard queue.entries.indices.contains(index) else { return }
        queue.currentIndex = index
        origin = .picked
        skippedCount = 0
        isPlayRequested = true
        startCurrentSong(acquisitionRetry: false, readyMode: readyMode)
    }

    /// Reorders the current queue for the current shuffle setting.
    private func reshuffleQueue() {
        guard !queue.entries.isEmpty else {
            unshuffled = nil
            return
        }
        if isShuffled {
            let current = queue.currentEntry
            let currentID = current?.id
            let entries = queue.entries
            var playedStations: [QueueEntry] = []
            var upcomingStations: [QueueEntry] = []
            if let index = queue.currentIndex, entries.indices.contains(index) {
                playedStations = entries[..<index].filter(\.isStation)
                upcomingStations = entries[(index + 1)...].filter(\.isStation)
            } else {
                upcomingStations = entries.filter(\.isStation)
            }
            unshuffled = entries
            let rest = entries.filter { $0.id != currentID && !$0.isStation }
            let shuffledRest = shuffleOrder(Array(rest.indices)).map { rest[$0] }
            queue = Queue(
                entries: playedStations + (current.map { [$0] } ?? []) + shuffledRest + upcomingStations,
                currentIndex: current == nil ? nil : playedStations.count
            )
        } else {
            let currentID = queue.currentEntry?.id
            let restored = unshuffled ?? queue.entries
            unshuffled = nil
            let index: Int?
            if let currentID {
                if let found = restored.firstIndex(where: { $0.id == currentID }) {
                    index = found
                } else {
                    index = min(max(queue.currentIndex ?? 0, 0), max(restored.count - 1, 0))
                }
            } else {
                index = nil
            }
            queue = Queue(entries: restored, currentIndex: index)
        }
    }

    // MARK: - Queue editing

    /// Inserts songs right after the current entry, or starts them when nothing is queued.
    ///
    /// With shuffle on they join both the shuffled order and the order shuffle replaced.
    ///
    /// - Parameter songs: The songs to insert, in order.
    public func playNext(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        guard let index = queue.currentIndex, queue.entries.indices.contains(index) else {
            play(songs, startingAt: 0)
            return
        }
        let added = makeEntries(songs)
        queue.entries.insert(contentsOf: added, at: index + 1)
        if let order = unshuffled {
            let currentID = queue.entries[index].id
            let at = order.firstIndex { $0.id == currentID }.map { $0 + 1 } ?? order.count
            var updated = order
            updated.insert(contentsOf: added, at: min(at, updated.count))
            unshuffled = updated
        }
        queueChanged()
    }

    /// Appends songs to the end of the queue, or starts them when nothing is queued.
    ///
    /// - Parameter songs: The songs to append, in order.
    public func playLast(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        if queue.entries.isEmpty {
            play(songs, startingAt: 0)
            return
        }
        let added = makeEntries(songs)
        let current = queue.currentIndex ?? -1
        let currentID = queue.entries.indices.contains(current) ? queue.entries[current].id : nil
        let at = queue.entries.indices.first { $0 > current && queue.entries[$0].isHidden } ?? queue.entries.count
        queue.entries.insert(contentsOf: added, at: at)
        if let order = unshuffled {
            let anchor = currentID.flatMap { id in order.firstIndex { $0.id == id } } ?? -1
            let orderAt = order.indices.first { $0 > anchor && order[$0].isHidden } ?? order.count
            var updated = order
            updated.insert(contentsOf: added, at: orderAt)
            unshuffled = updated
        }
        queueChanged()
    }

    /// Removes entries after the current one. Entries that are not after the current one are ignored.
    ///
    /// - Parameter ids: The ids of the entries to remove.
    public func removeUpcoming(_ ids: [Int]) {
        guard let current = queue.currentIndex, queue.entries.indices.contains(current) else { return }
        let wanted = Set(ids)
        let removed = Set(
            queue.entries.indices
                .filter { $0 > current && wanted.contains(queue.entries[$0].id) }
                .map { queue.entries[$0].id }
        )
        guard !removed.isEmpty else { return }
        queue.entries.removeAll { removed.contains($0.id) }
        if let order = unshuffled {
            unshuffled = order.filter { !removed.contains($0.id) }
        }
        queueChanged()
    }

    /// Moves upcoming entries together, keeping the current entry where it is.
    ///
    /// Entries that are not after the current one are ignored. In the order shuffle replaced, each moved
    /// entry goes after the entry it now stands behind.
    ///
    /// - Parameters:
    ///   - ids: The ids of the entries to move, in their current order.
    ///   - before: The id of the upcoming entry they go before, or nil for the end of the queue.
    public func moveUpcoming(_ ids: [Int], before: Int?) {
        guard let current = queue.currentIndex, queue.entries.indices.contains(current) else { return }
        let movingIDs = Set(ids)
        let upcoming = Array(queue.entries[(current + 1)...])
        let visible = upcoming.filter { !$0.isHidden }
        let hidden = upcoming.filter(\.isHidden)
        let moving = visible.filter { movingIDs.contains($0.id) }
        guard !moving.isEmpty else { return }
        if let before {
            guard !movingIDs.contains(before), visible.contains(where: { $0.id == before }) else { return }
        }
        let remaining = visible.filter { !movingIDs.contains($0.id) }
        let insertAt = before.flatMap { target in remaining.firstIndex { $0.id == target } } ?? remaining.count
        var reorderedVisible = remaining
        reorderedVisible.insert(contentsOf: moving, at: insertAt)
        let reordered = reorderedVisible + hidden
        guard reordered != upcoming else { return }
        queue.entries = Array(queue.entries[...current]) + reordered
        if let order = unshuffled {
            var restored = order.filter { !movingIDs.contains($0.id) }
            for offset in reordered.indices where movingIDs.contains(reordered[offset].id) {
                let entry = reordered[offset]
                let predecessorID = offset > 0 ? reordered[offset - 1].id : queue.entries[current].id
                if let at = restored.firstIndex(where: { $0.id == predecessorID }) {
                    restored.insert(entry, at: at + 1)
                } else {
                    restored.append(entry)
                }
            }
            unshuffled = restored
        }
        queueChanged()
    }

    /// Removes every entry after the current one; the current song keeps playing.
    public func clearUpcoming() {
        guard let current = queue.currentIndex, queue.entries.indices.contains(current),
              current + 1 < queue.entries.count
        else { return }
        let after = Array(queue.entries[(current + 1)...])
        let visible = after.filter { !$0.isHidden }
        guard !visible.isEmpty else { return }
        let removed = Set(visible.map(\.id))
        queue.entries = Array(queue.entries[...current]) + after.filter(\.isHidden)
        if let order = unshuffled {
            unshuffled = order.filter { !removed.contains($0.id) }
        }
        queueChanged()
    }

    /// Jumps to one entry of the queue and starts it at once.
    ///
    /// - Parameter id: The entry's id.
    public func jump(to id: Int) {
        guard let index = index(ofEntry: id) else { return }
        bumpPickGeneration()
        jumpToQueueIndex(index, readyMode: nil)
        dropPendingPick()
    }

    /// Reports a changed queue, drops a pick whose entry left, withdraws a prepared song that no longer follows,
    /// prepares the next song and tells the listener what plays.
    private func queueChanged() {
        if case .queue(let entryID) = pendingPlan, index(ofEntry: entryID) == nil {
            dropPendingPick()
        }
        let upcomingID = upcomingEntry?.id
        if let song = prepared, song.entryID != upcomingID {
            withdrawPrepared()
        }
        if let preparing = preparingEntryID, preparing != upcomingID {
            prepareTask?.cancel()
            prepareTask = nil
            preparingEntryID = nil
        }
        if let refused = refusedEntryID, refused != upcomingID {
            refusedEntryID = nil
        }
        if case .findingSongs = phase, let index = queue.currentIndex, index + 1 < queue.entries.count {
            queue.currentIndex = index + 1
            origin = .advanced
            startCurrentSong(acquisitionRetry: false)
            return
        }
        prepareNextIfNeeded()
        reportQueue()
        notifyQueueMoved()
        maintainStation()
    }

    /// Saves the shuffle and repeat choices to the library store.
    ///
    /// Writes are chained so an older settings snapshot never lands after a
    /// newer one.
    private func savePlayerSettings() {
        let settings = PlayerSettings(isShuffled: isShuffled, repeatMode: repeatMode)
        let library = self.library
        let previous = settingsTask
        settingsTask = Task {
            await previous?.value
            await library.setPlayerSettings(settings)
        }
    }

    /// Resumes, retries or starts the current song.
    public func play() {
        guard queue.currentIndex != nil, !queue.isEmpty else {
            return
        }
        cancelStationStart()
        switch phase {
        case .paused:
            resume()
        case .failed:
            retry()
        case .idle:
            origin = .picked
            skippedCount = 0
            isPlayRequested = true
            startCurrentSong(acquisitionRetry: false)
        case .resolving, .waiting, .buffering, .recovering, .findingSongs:
            isPlayRequested = true
        case .playing:
            isPlayRequested = true
        }
    }

    /// Pauses playback.
    public func pause() {
        guard phase != .idle else { return }
        cancelStationStart()
        isPlayRequested = false
        switch phase {
        case .playing, .buffering:
            setPhase(.paused)
            reporter.paused(position: position)
            notePosition(force: true, sendQueue: true)
            enqueueEngine { [engine = self.engine] in
                await engine.pause()
            }
            scheduleDeactivation()
        case .paused:
            scheduleDeactivation()
        case .idle, .resolving, .waiting, .recovering, .findingSongs, .failed:
            break
        }
    }

    /// Toggles between playing and paused.
    public func togglePlayPause() {
        if isPlayRequested {
            pause()
        } else {
            play()
        }
    }

    /// Moves to the next song, or pauses at the end of the queue.
    public func next() {
        guard !queue.entries.isEmpty else { return }
        let current = queue.currentIndex ?? -1
        let nextIndex = self.nextIndex(after: current)
        if case .findingSongs = phase, nextIndex == nil {
            return
        }
        origin = .advanced
        if let nextIndex {
            queue.currentIndex = nextIndex
            isPlayRequested = true
            startCurrentSong(acquisitionRetry: false)
        } else if repeatMode == .all {
            wrapToStart()
        } else if canFindSongs {
            findSongs()
        } else if !startWaitingPick() {
            switch phase {
            case .playing, .buffering, .paused:
                pause()
            case .failed:
                break
            default:
                endPlayback()
            }
        }
    }

    /// Restarts the queue at its first song, reshuffling when shuffle is on.
    private func wrapToStart() {
        guard !queue.entries.isEmpty else { return }
        let starts: [QueueEntry]
        if isShuffled {
            let pool = unshuffled ?? queue.entries
            starts = shuffleOrder(Array(pool.indices)).map { pool[$0] }
        } else {
            starts = queue.entries
        }
        let first: Int
        if playability.isServerReachable() {
            first = 0
        } else if let playable = starts.firstIndex(where: { playability.canPlay($0.song) }) {
            first = playable
        } else {
            // Nothing on the phone: the queue ends when it has no song to play.
            endPlayback()
            return
        }
        if isShuffled {
            queue = Queue(entries: starts, currentIndex: first)
        } else {
            queue.currentIndex = first
        }
        isPlayRequested = true
        resumePosition = nil
        resumeEntryID = nil
        startCurrentSong(acquisitionRetry: false)
    }

    /// Restarts the current song after three seconds, or moves to the previous one.
    public func previous() {
        guard let index = queue.currentIndex, queue.entries.indices.contains(index) else {
            return
        }
        origin = .picked
        skippedCount = 0
        let targetIndex: Int
        if position > 3 || index == 0 {
            targetIndex = index
        } else if playability.isServerReachable() {
            targetIndex = index - 1
        } else {
            targetIndex = queue.entries.indices[..<index].last { playability.canPlay(queue.entries[$0].song) }
                ?? index
        }
        queue.currentIndex = targetIndex
        isPlayRequested = true
        // A restarted song plays from the beginning, not from a restored position.
        resumePosition = nil
        resumeEntryID = nil
        startCurrentSong(acquisitionRetry: false)
    }

    /// Seeks to a position in the current song.
    ///
    /// A position outside a transcode reloads the transcode at that offset; a
    /// position beyond a growing stream is clamped to the received end.
    ///
    /// - Parameter position: The requested song position in seconds.
    public func seek(to position: TimeInterval) {
        let requested = max(0, position)
        if phase == .idle {
            // A restored song moves where it will resume from; nothing is loaded yet.
            guard let entry = queue.currentEntry else { return }
            self.position = requested
            positionDate = Date()
            resumePosition = requested
            resumeEntryID = entry.id
            notePosition(force: true)
            return
        }
        guard currentSong != nil else { return }
        let expected = token
        Task { [weak self] in
            await self?.performSeek(to: requested, token: expected)
        }
    }

    /// Retries the current song, ignoring a failed acquisition's cooldown.
    public func retry() {
        guard queue.currentEntry != nil else {
            return
        }
        if case .failed(.station) = phase {
            if let index = queue.currentIndex, index + 1 < queue.entries.count {
                origin = .advanced
                queue.currentIndex = index + 1
                isPlayRequested = true
                startCurrentSong(acquisitionRetry: false)
            } else if canFindSongs {
                findSongs()
            } else {
                endPlayback()
            }
            return
        }
        origin = .picked
        skippedCount = 0
        isPlayRequested = true
        startCurrentSong(acquisitionRetry: true)
    }

    /// Stops playback and clears the Now Playing surfaces.
    public func stop() {
        dropPendingPick()
        bumpPickGeneration()
        guard phase != .idle || currentSong != nil else { return }
        endPlayback()
    }

    /// Replaces the REST client after the account's API key changes.
    ///
    /// - Parameter connection: The connection carrying the new key.
    package func updateConnection(_ connection: ServerConnection) {
        let updated = RestClient(connection: connection, http: http)
        rest = updated
        let updatedNative = NativeAPI(connection: connection, http: http)
        native = updatedNative
        feeder.update(native: updatedNative)
        connectionRevision += 1
        acquisition.updateRest(updated)
        pendingAcquisition.updateRest(updated)
        reporter.updateRest(updated)
        queueKeeper.updateRest(updated)
        refusedEntryID = nil
        withdrawPrepared()
        feeder.cancel()
        maintainStation()
    }

    /// Sends counted plays that wait for the network, oldest first.
    package func drainPendingPlays() {
        reporter.drain()
    }

    /// Sends counted plays and waits for the drain to end or a timeout to pass.
    ///
    /// - Parameter timeout: How long to wait, in seconds.
    package func drainPendingPlaysAndWait(timeout: TimeInterval? = nil) async {
        await reporter.drainAndWait(timeout: timeout)
    }

    /// Stops playback for good when the account signs out.
    package func shutdown() {
        queueKeeper.stop()
        eventTask?.cancel()
        eventTask = nil
        sessionTask?.cancel()
        sessionTask = nil
        stop()
        dropPendingPick()
        bumpPickGeneration()
        endStation()
        queue = Queue()
        unshuffled = nil
        notifyQueueMoved()
        media.commands = nil
    }

    /// Ends playback for switching accounts: stores the queue and position, stops playback and waits for
    /// the engine and the pending plays to settle.
    package func close() async {
        await queueKeeper.finish()
        shutdown()
        await reporter.finish()
        await engineChain?.value
    }

    /// Restores the queue last saved on this phone, paused at the same position, without loading any audio.
    ///
    /// Does nothing when the queue is not empty or something plays. Call once when the session opens.
    package func restore() {
        guard queue.isEmpty, queue.currentIndex == nil, phase == .idle, currentSong == nil else { return }
        guard let stored = QueueKeeper.storedQueue(in: library) else { return }
        let saved = QueueKeeper.storedPosition(in: library)
        let position = saved.flatMap { saved in
            saved.index == stored.currentIndex && saved.songID == stored.songs[stored.currentIndex].id
                ? saved.seconds
                : nil
        } ?? 0
        let positions = stored.unshuffled.flatMap { positions in
            Self.isPermutation(positions, count: stored.songs.count) ? positions : nil
        }
        isShuffled = positions != nil
        installRestored(
            songs: stored.songs,
            currentIndex: stored.currentIndex,
            unshuffledPositions: positions,
            position: position,
            station: stored.station,
            stationIndices: stored.stationIndices,
            revealedIndices: stored.revealedIndices
        )
    }

    /// Restores the queue another device last saved on the server, when this phone has none, paused at the same position.
    ///
    /// Does nothing once the server was read, or while a queue is loaded or playing. A shuffle setting keeps shuffle on
    /// with the order the queue came in.
    package func restoreFromServer() async {
        guard !serverQueueChecked, !serverQueueFetching else { return }
        // The phone's own queue wins; the server's is only read when there is none.
        guard queue.isEmpty, queue.currentIndex == nil, phase == .idle, currentSong == nil else {
            serverQueueChecked = true
            return
        }
        serverQueueFetching = true
        defer { serverQueueFetching = false }
        do {
            let saved = try await rest.savedQueue()
            serverQueueChecked = true
            guard queue.isEmpty, queue.currentIndex == nil, phase == .idle, currentSong == nil,
                  let saved, saved.songs.indices.contains(saved.currentIndex) else { return }
            // With shuffle on, the queue arrived in shuffled order; its unshuffled order is the order it came in.
            let positions = isShuffled ? Array(0..<saved.songs.count) : nil
            installRestored(songs: saved.songs, currentIndex: saved.currentIndex, unshuffledPositions: positions, position: saved.position)
        } catch let error as HSError {
            if error == .unauthorized {
                onUnauthorized?()
            }
        } catch {
            // The next connection tries again.
        }
    }

    /// Writes the queue and its position at once and sends the queue to the server, for the app entering the background.
    package func flushSavedQueue() {
        queueKeeper.flush()
    }

    /// Installs a restored queue, paused at a position, without loading or reporting anything.
    ///
    /// - Parameters:
    ///   - songs: The songs in play order.
    ///   - currentIndex: The index of the song playback stopped at.
    ///   - unshuffledPositions: The play-order positions in the order shuffle replaced, when shuffle is on.
    ///   - position: The position within that song, in seconds.
    ///   - station: The station the queue belonged to, when it was a station.
    ///   - stationIndices: The indices of station entries in the restored songs.
    ///   - revealedIndices: The indices of station entries that had begun playing.
    private func installRestored(
        songs: [Song],
        currentIndex: Int,
        unshuffledPositions: [Int]?,
        position seconds: TimeInterval,
        station: StationSession? = nil,
        stationIndices: [Int]? = nil,
        revealedIndices: [Int]? = nil
    ) {
        guard songs.indices.contains(currentIndex) else { return }
        let stationSet = Set(stationIndices ?? [])
        let revealedSet = Set(revealedIndices ?? [])
        let entries = songs.enumerated().map { offset, song -> QueueEntry in
            nextEntryID += 1
            return QueueEntry(
                id: nextEntryID,
                song: song,
                isStation: stationSet.contains(offset),
                isRevealed: station != nil && revealedSet.contains(offset)
            )
        }
        self.station = station
        stationProblem = nil
        queue = Queue(entries: entries, currentIndex: currentIndex)
        unshuffled = unshuffledPositions.map { positions in positions.map { entries[$0] } }
        let entry = entries[currentIndex]
        var position = max(0, seconds)
        if let duration = entry.song.duration, duration > 0, position >= duration {
            // A position past the end starts the song again.
            position = 0
        }
        self.position = position
        positionDate = Date()
        duration = entry.song.duration
        resumePosition = position
        resumeEntryID = entry.id
        if let stored = storedQueue() {
            queueKeeper.restored(
                stored,
                position: StoredQueuePosition(index: stored.currentIndex, songID: entry.song.id, seconds: position)
            )
        }
        notifyQueueMoved()
    }

    /// Whether the values are each index from zero up to the count exactly once.
    ///
    /// - Parameters:
    ///   - positions: The values to check.
    ///   - count: How many indices there are.
    /// - Returns: True when they form a permutation.
    private static func isPermutation(_ positions: [Int], count: Int) -> Bool {
        guard positions.count == count else { return false }
        return Set(positions) == Set(0..<count)
    }

    /// The queue as it is kept: trimmed around the current song, with the shuffle order as play-order positions.
    ///
    /// - Returns: The stored queue, or nil when the queue is empty.
    private func storedQueue() -> StoredQueue? {
        let entries = queue.entries
        guard !entries.isEmpty else { return nil }
        let current = queue.currentIndex ?? 0
        guard entries.indices.contains(current) else { return nil }
        let start = Self.storedQueueStart(count: entries.count, currentIndex: current)
        let end = min(start + Self.storedQueueLimit, entries.count)
        let range = start..<end
        let songs = range.map { entries[$0].song }
        var positions: [Int]?
        if let unshuffled, !unshuffled.isEmpty {
            let playOrder = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($0.element.id, $0.offset) })
            positions = unshuffled.compactMap { entry in
                guard let index = playOrder[entry.id], range.contains(index) else { return nil }
                return index - start
            }
            if positions?.isEmpty == true {
                positions = nil
            }
        }
        var stationIndices: [Int]?
        var revealedIndices: [Int]?
        if station != nil {
            stationIndices = range.filter { entries[$0].isStation }.map { $0 - start }
            revealedIndices = range.filter { entries[$0].isStation && entries[$0].isRevealed }.map { $0 - start }
        }
        return StoredQueue(
            songs: songs,
            unshuffled: positions,
            currentIndex: current - start,
            station: station,
            stationIndices: stationIndices,
            revealedIndices: revealedIndices
        )
    }

    /// How many songs a stored queue keeps at most.
    private static let storedQueueLimit = 1000
    /// How many songs before the current one a stored queue keeps.
    private static let storedQueueBefore = 500

    /// The first index a stored queue keeps, so the current song sits near the middle.
    ///
    /// - Parameters:
    ///   - count: The queue's length.
    ///   - currentIndex: The current song's index.
    /// - Returns: The first kept index.
    private static func storedQueueStart(count: Int, currentIndex: Int) -> Int {
        guard count > storedQueueLimit else { return 0 }
        return min(max(currentIndex - storedQueueBefore, 0), count - storedQueueLimit)
    }

    /// Records the current position with the queue keeper.
    ///
    /// - Parameters:
    ///   - force: Whether the position is written even when it moved less than five seconds.
    ///   - sendQueue: Whether the queue is sent to the server as well.
    private func notePosition(force: Bool, sendQueue: Bool = false) {
        guard let index = queue.currentIndex, queue.entries.indices.contains(index) else { return }
        let entry = queue.entries[index]
        // The stored queue is trimmed around the current song, so the position uses its index there.
        let storedIndex = index - Self.storedQueueStart(count: queue.entries.count, currentIndex: index)
        queueKeeper.positionChanged(
            StoredQueuePosition(index: storedIndex, songID: entry.song.id, seconds: position),
            force: force,
            sendQueue: sendQueue
        )
    }

    /// Applies one server event to the playback queues and the acquisition flows.
    ///
    /// - Parameter event: The event to apply.
    package func apply(_ event: ServerEvent) {
        if case .trackAvailability(let songID, let availability) = event {
            updateAvailability(availability, songID: songID)
        }
        if case .trackUpgraded(let songID, let shift, _) = event {
            fileUpgraded(songID: songID, shift: shift)
        }
        acquisition.apply(event)
        pendingAcquisition.apply(event)
    }

    /// Updates every copy of a song in the queue and in a waiting pick's list.
    ///
    /// - Parameters:
    ///   - availability: The song's new stored state.
    ///   - songID: The song's client id.
    private func updateAvailability(_ availability: Availability, songID: String) {
        let matches: (Song) -> Bool = { $0.id == songID && $0.availability != availability }
        mapSongs(matches) { $0.withAvailability(availability) }
        if availability.isStored {
            refusedEntryID = nil
            prepareNextIfNeeded()
            if let song = currentSong, song.id == songID, currentDelivery != nil,
               currentDelivery != .growing {
                refreshCurrentSong()
            }
        }
    }

    /// Moves the current song over to a better file the server has now, and prepares the next song again from its own.
    ///
    /// - Parameters:
    ///   - songID: The song whose file was replaced.
    ///   - shift: What to add to a position in the old file to get the same moment in the better one.
    private func fileUpgraded(songID: String, shift: TimeInterval) {
        forgetKeptCopy(songID: songID)
        if let entry = upcomingEntry, entry.song.id == songID,
           prepared?.entryID == entry.id || preparingEntryID == entry.id {
            withdrawPrepared()
            prepareNextIfNeeded()
        }
        guard let song = currentSong, song.id == songID, currentDelivery != nil else { return }
        switch phase {
        case .playing, .buffering, .paused:
            break
        case .idle, .resolving, .waiting, .recovering, .findingSongs, .failed:
            return
        }
        let expected = token
        betterFileTask?.cancel()
        betterFileTask = Task { [weak self] in
            await self?.replaceCurrentFile(songID: songID, shift: shift, token: expected)
        }
    }

    /// Forgets the copy of a song kept on the phone, because the server has a better file now.
    ///
    /// - Parameter songID: The song whose file changed.
    private func forgetKeptCopy(songID: String) {
        Task { [songFiles] in
            await songFiles.outdated(songID: songID)
        }
    }

    /// Looks up the better file and hands it to the engine. Without one the song plays on as it is.
    ///
    /// - Parameters:
    ///   - songID: The current song's client id.
    ///   - shift: What to add to a position in the old file to get the same moment in the better one.
    ///   - expected: The token of the song.
    private func replaceCurrentFile(songID: String, shift: TimeInterval, token expected: Int) async {
        do {
            let lookup = try await rest.song(id: songID)
            guard !Task.isCancelled, isCurrent(expected) else { return }
            if let row = lookup?.song {
                onSongRead?(row)
            }
            // A transcode would sound no better than what plays now, and the loaded file is no better than itself:
            // the quick copy may have switched to the stored file before its alignment arrived.
            guard let file = lookup?.file,
                  file != loadedFile,
                  FormatPolicy.delivery(contentType: file.contentType, suffix: file.suffix) == .raw else { return }
            let playable = try makeSource(for: file, songID: songID, at: 0)
            betterFile = BetterFile(file: file, playable: playable, shift: shift)
            let item = EngineItem(
                token: expected,
                source: playable.source,
                contentType: playable.contentType,
                timeBase: playable.timeBase
            )
            await performEngine { [engine = self.engine] in
                await engine.replaceCurrent(with: item, shift: shift)
            }
        } catch {
            guard !Task.isCancelled, isCurrent(expected) else { return }
            if error as? HSError == .unauthorized {
                onUnauthorized?()
            }
        }
    }

    /// Takes over the better file that is heard now.
    ///
    /// The engine reports its position in the better file right after; Now Playing is published with that
    /// position, which differs from the last one by the shift.
    private func adoptBetterFile() {
        guard let better = betterFile else { return }
        betterFile = nil
        loadedFile = better.file
        currentKept = nil
        file = better.file
        currentDelivery = better.playable.delivery
        currentContentType = better.playable.contentType
        limitsToStereo = better.playable.limitsToStereo
        sourceRevision = better.playable.revision
        rawFallbackUsed = false
        received = nil
        adoptedFiles += 1
        awaitsPositionPublish = true
        prepareNextIfNeeded()
    }

    /// Forgets a better file, because the engine no longer has it.
    private func forgetBetterFile() {
        betterFileTask?.cancel()
        betterFileTask = nil
        betterFile = nil
    }

    /// Updates every copy of a song in the queue with an optimistic or restored change.
    ///
    /// - Parameter change: The change to apply.
    package func apply(_ change: EntityChange) {
        mapSongs({ $0.id == change.id }) { $0.applying(change) }
    }

    /// Applies a change to every copy of the matching songs in the queue, the shuffle order and a waiting pick.
    ///
    /// - Parameters:
    ///   - matches: Whether a song is one of the copies.
    ///   - transform: The change to apply to each copy.
    private func mapSongs(_ matches: (Song) -> Bool, _ transform: (Song) -> Song) {
        if queue.entries.contains(where: { matches($0.song) }) {
            for index in queue.entries.indices where matches(queue.entries[index].song) {
                queue.entries[index].song = transform(queue.entries[index].song)
            }
        }
        if let order = unshuffled, order.contains(where: { matches($0.song) }) {
            var updated = order
            for index in updated.indices where matches(updated[index].song) {
                updated[index].song = transform(updated[index].song)
            }
            unshuffled = updated
        }
        if case .newQueue(var songs, let originalIndex, let shuffled, let source) = pendingPlan,
           songs.contains(where: matches) {
            for index in songs.indices where matches(songs[index]) {
                songs[index] = transform(songs[index])
            }
            pendingPlan = .newQueue(songs: songs, originalIndex: originalIndex, shuffled: shuffled, source: source)
        }
        if let stored = storedQueue() {
            queueKeeper.songsChanged(stored)
        }
    }

    /// Reads the current song again, so a like, rating or library change made elsewhere reaches the player.
    ///
    /// The lookup only feeds `onSongRead` and the stored file, never the playback state.
    package func refreshCurrentSong() {
        guard phase != .idle else {
            refreshRestoredSong()
            return
        }
        guard let song = currentSong else { return }
        let expected = token
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            guard let lookup = try? await self.rest.song(id: song.id) else { return }
            guard self.isCurrent(expected) else { return }
            self.onSongRead?(lookup.song)
            if self.currentDelivery != .growing, self.currentKept == nil {
                self.file = lookup.file
            }
        }
    }

    /// Reads the restored current song again while nothing plays, so a like or library change made elsewhere shows.
    private func refreshRestoredSong() {
        guard let song = queue.current else { return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            guard let lookup = try? await self.rest.song(id: song.id) else { return }
            guard self.phase == .idle, self.queue.current?.id == song.id else { return }
            self.onSongRead?(lookup.song)
        }
    }

    /// Tells the listener which song is current for a queue restored before the listener was given the callback.
    package func announceRestoredQueue() {
        guard phase == .idle, queue.current != nil else { return }
        notifyQueueMoved()
    }

    /// Asks the acquisition flows to resync with the server after lost events.
    package func resync() {
        acquisition.resync()
        pendingAcquisition.resync()
    }

    // MARK: - Stations

    /// Starts a station from a seed and returns once it plays, or the error that stopped it.
    ///
    /// What plays goes on while the server builds the station. Another play,
    /// pick, jump, stop or station start, or a pause while waiting, ends the
    /// start at once: the method returns nil and nothing changes.
    ///
    /// - Parameter seed: The seed the station is built from.
    /// - Returns: Nil when the station started or the start was superseded, or the error.
    package func startStation(_ seed: StationSeed) async -> HSError? {
        bumpPickGeneration()
        let expected = pickGeneration
        let request = Task { [weak self] () -> Result<StartedStation, HSError> in
            guard let self else { return .failure(.cancelled) }
            do {
                let started = try await self.feeder.station(for: .station(seed), excluding: []) { song in
                    self.isPlayable(song)
                }
                return .success(started)
            } catch let error as HSError {
                return .failure(error)
            } catch {
                return .failure(.unreachable)
            }
        }
        stationStartTask = request
        let result = await request.value
        let isCurrentStart = !request.isCancelled && pickGeneration == expected
        if pickGeneration == expected {
            stationStartTask = nil
        }
        guard isCurrentStart else { return nil }
        switch result {
        case .failure(let error):
            if error == .cancelled { return nil }
            if error == .unauthorized { onUnauthorized?() }
            return error
        case .success(let started):
            endStation()
            autoplayFailedFor = nil
            if isShuffled {
                isShuffled = false
                unshuffled = nil
            }
            repeatMode = .off
            savePlayerSettings()
            queue = Queue(entries: makeEntries(started.songs, isStation: true), currentIndex: 0)
            station = started.session
            let isTrack: Bool
            if case .track(_) = seed { isTrack = true } else { isTrack = false }
            origin = isTrack ? .picked : .advanced
            skippedCount = 0
            isPlayRequested = true
            resumePosition = nil
            resumeEntryID = nil
            onPicked?(.station(seed))
            startCurrentSong(acquisitionRetry: false)
            dropPendingPick()
            return nil
        }
    }

    /// Clears a station problem and asks for more songs, for Try Again after a
    /// connection returned.
    package func resumeStation() {
        stationProblem = nil
        autoplayFailedFor = nil
        if case .findingSongs = phase, let index = queue.currentIndex, let next = nextIndex(after: index) {
            // The server is back while the player waited for station songs: play the next song now.
            queue.currentIndex = next
            if isPlayRequested {
                startCurrentSong(acquisitionRetry: false)
            } else {
                queueChanged()
            }
            return
        }
        maintainStation()
    }

    /// Asks for more station songs when fewer than five station entries follow
    /// the current one; the one place that asks.
    ///
    /// Returns while nothing plays, so a restored queue makes no request before
    /// the listener presses play.
    private func maintainStation() {
        guard phase != .idle else { return }
        guard playability.isServerReachable() else { return }
        guard !feeder.isRunning else { return }
        if let station {
            guard !station.isExhausted else { return }
            let current = queue.currentIndex ?? -1
            let ahead = queue.entries.dropFirst(current + 1).filter(\.isStation).count
            guard ahead < StationFeeder.lookahead else { return }
            let excluding = queue.entries.suffix(StationFeeder.exclusionLimit).map(\.song.id)
            let sessionID = station.id
            feeder.refill(
                session: sessionID,
                excluding: Array(excluding),
                isPlayable: { [weak self] song in self?.isPlayable(song) ?? false }
            ) { [weak self] result in
                self?.stationRefilled(result, sessionID: sessionID)
            }
            return
        }
        guard isAutoplayOn, repeatMode != .all else { return }
        guard let index = queue.currentIndex, queue.entries.indices.contains(index),
              index == queue.entries.count - 1, let current = queue.currentEntry
        else { return }
        guard current.id != autoplayFailedFor else { return }
        let tracks = queue.entries.suffix(StationFeeder.autoplaySeedCount).reversed().map(\.song.id)
        let excluding = queue.entries.suffix(StationFeeder.exclusionLimit).map(\.song.id)
        let entryID = current.id
        feeder.start(
            .queue(Array(tracks)),
            excluding: Array(excluding),
            isPlayable: { [weak self] song in self?.isPlayable(song) ?? false }
        ) { [weak self] result in
            self?.autoplayStarted(result, entryID: entryID)
        }
    }

    /// Applies the Autoplay station start answer; a failure is silent.
    ///
    /// - Parameters:
    ///   - result: The started station, or the request's error.
    ///   - entryID: The queue entry Autoplay was asked for.
    private func autoplayStarted(_ result: Result<StartedStation, HSError>, entryID: Int) {
        guard station == nil, isAutoplayOn else { return }
        switch result {
        case .failure(let error):
            if error == .unauthorized {
                // The key is being replaced: the station is asked again on the new connection.
                if isConnectionChanging { return }
                onUnauthorized?()
            }
            autoplayFailedFor = entryID
            if case .findingSongs = phase {
                if !startWaitingPick() {
                    endPlayback()
                }
            }
        case .success(let started):
            station = started.session
            stationProblem = nil
            let added = makeEntries(started.songs, isStation: true)
            queue.entries.append(contentsOf: added)
            if let order = unshuffled {
                unshuffled = order + added
            }
            queueChanged()
        }
    }

    /// Removes the upcoming songs of an Autoplay station and ends it.
    ///
    /// A station started from a listener's seed is left alone. The playing
    /// song goes on.
    private func endAutoplay() {
        guard let station, station.seed == nil else { return }
        feeder.cancel()
        if let current = queue.currentIndex, queue.entries.indices.contains(current) {
            let removed = Set(queue.entries[(current + 1)...].filter(\.isStation).map(\.id))
            if !removed.isEmpty {
                queue.entries.removeAll { removed.contains($0.id) }
                if let order = unshuffled {
                    unshuffled = order.filter { !removed.contains($0.id) }
                }
            }
        }
        self.station = nil
        stationProblem = nil
        queueChanged()
        publishNowPlaying()
        if case .findingSongs = phase {
            if !startWaitingPick() {
                endPlayback()
            }
        }
    }

    /// Applies one station refill answer.
    ///
    /// - Parameters:
    ///   - result: The playable songs, or the request's error; an empty list means the station ran out.
    ///   - sessionID: The station session that asked.
    private func stationRefilled(_ result: Result<[Song], HSError>, sessionID: String) {
        guard let station, station.id == sessionID else { return }
        switch result {
        case .success(let songs):
            if songs.isEmpty {
                markStationExhausted()
                return
            }
            let added = makeEntries(songs, isStation: true)
            queue.entries.append(contentsOf: added)
            if let order = unshuffled {
                unshuffled = order + added
            }
            stationProblem = nil
            queueChanged()
        case .failure(let error):
            if error == .notFound {
                markStationExhausted()
                return
            }
            if error == .unauthorized {
                // The key is being replaced: the station is asked again on the new connection.
                if isConnectionChanging { return }
                onUnauthorized?()
            }
            stationProblem = error
            if case .findingSongs = phase {
                isPlayRequested = false
                setPhase(.failed(.station(error)))
                scheduleDeactivation()
            }
        }
    }

    /// Marks the station as having no more songs, and ends what waited for them.
    private func markStationExhausted() {
        station?.isExhausted = true
        if case .findingSongs = phase {
            if !startWaitingPick() {
                endPlayback()
            }
        }
    }

    /// Drops the station the player was following, without changing the queue.
    private func endStation() {
        station = nil
        stationProblem = nil
        feeder.cancel()
    }

    /// Raises the pick generation and ends any station start in flight.
    private func bumpPickGeneration() {
        self.pickGeneration += 1
        stationStartTask?.cancel()
        stationStartTask = nil
    }

    /// Ends a station start in flight, leaving the pick generation as it is.
    private func cancelStationStart() {
        guard stationStartTask != nil else { return }
        stationStartTask?.cancel()
        stationStartTask = nil
    }

    /// Waits for station songs to continue after the loaded songs end.
    ///
    /// Finishes the report, stops the engine and leaves the finding phase;
    /// the last song stays as the current song so Now Playing stays.
    private func findSongs() {
        reporter.finished(position: position)
        token = nextToken()
        cancelTasks()
        forgetPrepared()
        acquisition.clear()
        enqueueEngine { [engine = self.engine] in
            await engine.stop()
        }
        if currentSong == nil {
            currentSong = queue.current
        }
        currentDelivery = nil
        currentContentType = nil
        loadedFile = nil
        currentKept = nil
        received = nil
        position = 0
        positionDate = Date()
        duration = currentSong?.duration
        awaitsPositionPublish = false
        isPlayRequested = true
        setPhase(.findingSongs)
        maintainStation()
    }

    // MARK: - Song start and resolution

    /// Starts the current song with a fresh token.
    private func startCurrentSong(acquisitionRetry: Bool, readyMode: AcquisitionService.Mode? = nil) {
        guard let entry = queue.currentEntry else {
            endPlayback()
            return
        }
        let song = entry.song
        revealStationEntry(entry.id)
        if entry.id != resumeEntryID {
            resumePosition = nil
            resumeEntryID = nil
        }
        reporter.finished(position: position)
        startReadyMode = readyMode
        token = nextToken()
        cancelTasks()
        forgetPrepared()
        refusedEntryID = nil
        acquisition.leave()
        currentSong = song
        currentDelivery = nil
        currentContentType = nil
        currentAcquisitionRetry = acquisitionRetry
        streamRetryAttempts = 0
        streamRetryPosition = 0
        rawFallbackUsed = false
        position = resumePosition ?? 0
        positionDate = Date()
        received = nil
        duration = song.duration
        file = nil
        loadedFile = nil
        currentKept = nil
        awaitsPositionPublish = false
        cancelDeactivation()
        enqueueEngine { [engine = self.engine] in
            await engine.stop()
        }
        phase = .resolving
        publishNowPlaying()
        reportQueue()
        notifyQueueMoved()
        maintainStation()
        let expected = token
        resolveTask = Task { [weak self] in
            await self?.resolve(song: song, token: expected)
        }
    }

    /// Marks a station entry as begun; shuffle turns off keeping the present order.
    ///
    /// - Parameter id: The queue entry's id.
    private func revealStationEntry(_ id: Int) {
        guard let index = index(ofEntry: id), queue.entries[index].isStation else { return }
        queue.entries[index].isRevealed = true
        if isShuffled {
            isShuffled = false
            unshuffled = nil
            savePlayerSettings()
        }
    }

    /// Looks up the stored file and either loads it or starts acquiring.
    private func resolve(song: Song, token expected: Int) async {
        if startReadyMode == .growing {
            startReadyMode = nil
            await loadGrowing(token: expected)
            return
        }
        startReadyMode = nil
        let start = resumePosition ?? 0
        if let kept = await songFiles.kept(songID: song.id) {
            guard isCurrent(expected) else { return }
            if await loadKept(kept, token: expected, at: start) {
                checkKept(kept, token: expected)
                return
            }
            await songFiles.unreadable(songID: song.id, fileName: kept.fileName)
        }
        guard isCurrent(expected) else { return }
        do {
            let lookup = try await rest.song(id: song.id)
            guard isCurrent(expected) else { return }
            if let row = lookup?.song {
                onSongRead?(row)
            }
            if let file = lookup?.file {
                await loadStored(file: file, token: expected, at: start)
            } else if !canAcquire {
                finalFailure(token: expected, .acquisition(reason: .permissionDenied, detail: nil))
            } else {
                // A song that must be fetched starts from the beginning.
                if resumePosition != nil || resumeEntryID != nil || position != 0 {
                    resumePosition = nil
                    resumeEntryID = nil
                    position = 0
                    positionDate = Date()
                    publishNowPlaying()
                    notePosition(force: true)
                }
                acquisition.request(id: song.id, retry: currentAcquisitionRetry)
            }
        } catch let error as HSError {
            guard isCurrent(expected) else { return }
            if error == .unauthorized {
                onUnauthorized?()
                finalFailure(token: expected, .playback(error))
            } else if Self.isUnreachableLookupError(error), origin == .advanced, let jump = laterOnPhoneIndex() {
                // The server is gone while playback moved on: skip at once to the next song on the phone.
                onServerLost?()
                queue.currentIndex = jump
                startCurrentSong(acquisitionRetry: false)
            } else if Self.isTransientLookupError(error) {
                scheduleRecovery(error: error, token: expected, target: .lookup)
            } else {
                finalFailure(token: expected, .playback(error))
            }
        } catch {
            guard isCurrent(expected) else { return }
            finalFailure(token: expected, .playback(.unreachable))
        }
    }

    /// Loads a stored file as raw or transcode, starting at a position.
    private func loadStored(file: StoredFile, token expected: Int, at start: TimeInterval) async {
        guard isCurrent(expected), let song = currentSong else { return }
        self.file = file
        loadedFile = file
        do {
            let playable = try makeSource(for: file, songID: song.id, at: start)
            guard isCurrent(expected) else { playable.source.close(); return }
            currentKept = playable.kept
            limitsToStereo = playable.limitsToStereo
            sourceRevision = playable.revision
            await loadEngine(
                token: expected,
                source: playable.source,
                contentType: playable.contentType,
                timeBase: playable.timeBase,
                at: playable.offset,
                delivery: playable.delivery
            )
        } catch let error as HSError {
            guard isCurrent(expected) else { return }
            finalFailure(token: expected, .playback(error))
        } catch {
            guard isCurrent(expected) else { return }
            finalFailure(token: expected, .playback(.invalid(detail: "Could not create the audio file.")))
        }
    }

    /// Loads the copy of the song kept on the phone, at a position.
    ///
    /// - Parameters:
    ///   - kept: The kept copy.
    ///   - expected: The token of the current song.
    ///   - start: The position to start at.
    /// - Returns: False when the kept file cannot be opened, so the song must come from the server.
    private func loadKept(_ kept: KeptSong, token expected: Int, at start: TimeInterval) async -> Bool {
        guard isCurrent(expected), currentSong != nil else { return false }
        let playable: PlayableSource
        do {
            playable = try makeKeptSource(for: kept, at: start)
        } catch {
            return false
        }
        file = kept.file
        loadedFile = kept.isTranscode ? nil : kept.file
        currentKept = kept
        limitsToStereo = playable.limitsToStereo
        sourceRevision = playable.revision
        await loadEngine(
            token: expected,
            source: playable.source,
            contentType: playable.contentType,
            timeBase: 0,
            at: start,
            delivery: .raw
        )
        return true
    }

    /// Looks the kept copy up on the server beside playback: a changed file drops the kept copy, this play goes on.
    ///
    /// Errors other than an unauthorized answer are ignored, since the kept copy plays on its own.
    ///
    /// - Parameters:
    ///   - kept: The kept copy being played.
    ///   - expected: The token of the current song.
    private func checkKept(_ kept: KeptSong, token expected: Int) {
        keptCheckTask?.cancel()
        keptCheckTask = Task { [weak self] in
            guard let self else { return }
            do {
                let lookup = try await self.rest.song(id: kept.songID)
                if let row = lookup?.song, self.isCurrent(expected) {
                    self.onSongRead?(row)
                }
                // The copy is stale even when the listener skipped the song: the next play must not use it.
                if let file = lookup?.file, Self.keptCopyIsStale(kept, against: file) {
                    if await self.songFiles.outdated(songID: kept.songID) {
                        self.onDownloadOutdated?(kept.songID)
                    }
                }
            } catch let error as HSError {
                if error == .unauthorized, self.isCurrent(expected) {
                    self.onUnauthorized?()
                }
            } catch {
                // The kept copy plays on its own.
            }
        }
    }

    /// Whether the server's stored file no longer matches the kept copy's stored file.
    ///
    /// - Parameters:
    ///   - kept: The kept copy.
    ///   - file: The stored file the server reports now.
    /// - Returns: True when size or suffix differ.
    private static func keptCopyIsStale(_ kept: KeptSong, against file: StoredFile) -> Bool {
        file.size != kept.file.size || file.suffix.lowercased() != kept.file.suffix.lowercased()
    }

    /// Checks a kept copy prepared for the next song against the server, beside playback.
    ///
    /// A stale copy is removed and the next song is prepared again from the server.
    ///
    /// - Parameters:
    ///   - kept: The kept copy.
    ///   - entryID: The queue entry the copy is prepared for.
    private func checkPreparedKept(_ kept: KeptSong, entryID: Int) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let lookup = try await self.rest.song(id: kept.songID)
                if let file = lookup?.file, Self.keptCopyIsStale(kept, against: file) {
                    let isDownload = await self.songFiles.outdated(songID: kept.songID)
                    // A download keeps its file until a new one replaces it, so it stays prepared.
                    if isDownload {
                        self.onDownloadOutdated?(kept.songID)
                        return
                    }
                    guard self.prepared?.entryID == entryID, self.prepared?.kept != nil else { return }
                    self.withdrawPrepared()
                    self.prepareNextIfNeeded()
                }
            } catch let error as HSError {
                if error == .unauthorized, self.upcomingEntry?.id == entryID {
                    self.onUnauthorized?()
                }
            } catch {
                // The kept copy plays on its own.
            }
        }
    }

    /// Loads a growing stream from the beginning.
    private func loadGrowing(token expected: Int) async {
        guard isCurrent(expected), let song = currentSong else { return }
        file = nil
        loadedFile = nil
        currentKept = nil
        do {
            let source = try makeLinearSource(
                songID: song.id,
                delivery: .growing,
                offset: 0,
                limitsToStereo: limitsToStereo,
                file: nil
            )
            guard isCurrent(expected) else { source.close(); return }
            sourceRevision = connectionRevision
            await loadEngine(
                token: expected,
                source: source,
                contentType: FormatPolicy.transcodedContentType,
                timeBase: 0,
                at: 0,
                delivery: .growing
            )
        } catch let error as HSError {
            guard isCurrent(expected) else { return }
            finalFailure(token: expected, .playback(error))
        } catch {
            guard isCurrent(expected) else { return }
            finalFailure(token: expected, .playback(.invalid(detail: "Could not create the audio file.")))
        }
    }

    /// Builds the source for one stored file, raw or transcoded, starting at a position.
    ///
    /// The returned source does not become the current one until the engine loads
    /// it; `revision` is the connection revision it was built for.
    private func makeSource(
        for file: StoredFile,
        songID: String,
        at start: TimeInterval
    ) throws -> PlayableSource {
        let stereo = FormatPolicy.limitsToStereo(channels: file.channels)
        let delivery = FormatPolicy.delivery(contentType: file.contentType, suffix: file.suffix)
        if delivery == .raw {
            let source = try makeRangedSource(songID: songID, file: file)
            return PlayableSource(
                source: source,
                contentType: file.contentType,
                timeBase: 0,
                offset: start,
                delivery: .raw,
                limitsToStereo: stereo,
                revision: connectionRevision,
                kept: nil
            )
        }
        let offset = transcodeStart(start, limitsToStereo: stereo)
        let source = try makeLinearSource(
            songID: songID,
            delivery: .transcode,
            offset: offset,
            limitsToStereo: stereo,
            file: file
        )
        return PlayableSource(
            source: source,
            contentType: FormatPolicy.transcodedContentType,
            timeBase: offset,
            offset: 0,
            delivery: .transcode,
            limitsToStereo: stereo,
            revision: connectionRevision,
            kept: nil
        )
    }

    /// Builds the source that reads the copy of a song kept on the phone.
    ///
    /// A kept transcode is an Ogg Opus file; any other kept file plays as its stored file did.
    ///
    /// - Parameters:
    ///   - kept: The kept copy.
    ///   - start: The position within the kept file.
    /// - Returns: The source and its delivery facts.
    private func makeKeptSource(for kept: KeptSong, at start: TimeInterval) throws -> PlayableSource {
        let source = try FileSource(url: kept.url)
        let stereo = FormatPolicy.limitsToStereo(channels: kept.file.channels)
        let contentType = kept.isTranscode ? FormatPolicy.transcodedContentType : kept.file.contentType
        return PlayableSource(
            source: source,
            contentType: contentType,
            timeBase: 0,
            offset: start,
            delivery: .raw,
            limitsToStereo: stereo,
            revision: connectionRevision,
            kept: kept
        )
    }

    /// Builds a ranged source for a stored raw stream, keeping the file on the phone once every byte arrived.
    ///
    /// - Parameters:
    ///   - songID: The song's client id.
    ///   - file: The stored file, when known; without it the file is not kept.
    /// - Returns: The source.
    private func makeRangedSource(songID: String, file: StoredFile?) throws -> RangedSource {
        let fileURL = try mediaDirectory.createFile()
        let sparse = try SparseFile(url: fileURL)
        let request = rest.streamRequest(id: songID, delivery: .raw)
        return RangedSource(
            request: request,
            http: http,
            file: sparse,
            onComplete: file.map { keepWhenComplete(songID: songID, file: $0, isTranscode: false) }
        )
    }

    /// The position a transcode can start at: stereo-limited ones start on whole seconds.
    private func transcodeStart(_ position: TimeInterval, limitsToStereo stereo: Bool) -> TimeInterval {
        stereo ? position.rounded(.down) : position
    }

    /// Builds a linear source for a transcode or growing stream, keeping a whole transcode once every byte arrived.
    ///
    /// Quick copies, and transcodes that start after the beginning of the song, are never kept.
    ///
    /// - Parameters:
    ///   - songID: The song's client id.
    ///   - delivery: What the stream delivers.
    ///   - offset: The position the stream starts at.
    ///   - stereo: Whether a transcode is limited to stereo channels.
    ///   - file: The stored file, when known; without it the stream is not kept.
    /// - Returns: The source.
    private func makeLinearSource(
        songID: String,
        delivery: Delivery,
        offset: TimeInterval,
        limitsToStereo stereo: Bool,
        file: StoredFile?
    ) throws -> LinearSource {
        let fileURL = try mediaDirectory.createFile()
        let sparse = try SparseFile(url: fileURL)
        let request = rest.streamRequest(
            id: songID,
            delivery: delivery,
            offset: offset,
            limitsToStereo: stereo
        )
        let keep: (@Sendable (URL) -> Void)? = if delivery == .transcode, offset <= 0, let file {
            keepWhenComplete(songID: songID, file: file, isTranscode: true)
        } else {
            nil
        }
        return LinearSource(request: request, http: http, file: sparse, onComplete: keep)
    }

    /// Makes the completion callback that hard-links a finished file into the songs folder and records it.
    ///
    /// The link is made at once, before the source can remove its temporary file, so no byte is copied;
    /// the row is saved afterwards.
    ///
    /// - Parameters:
    ///   - songID: The song's client id.
    ///   - file: The stored file the source was built from.
    ///   - isTranscode: Whether the source is a transcode.
    /// - Returns: The callback the source calls when every byte arrived.
    private nonisolated func keepWhenComplete(
        songID: String,
        file: StoredFile,
        isTranscode: Bool
    ) -> @Sendable (URL) -> Void {
        let cache = songFiles
        let directory = songFiles.directory
        let fileName = UUID().uuidString.lowercased()
        return { sourceURL in
            let linked = directory.appendingPathComponent(fileName)
            do {
                try FileManager.default.linkItem(at: sourceURL, to: linked)
            } catch {
                return
            }
            Task {
                await cache.keep(linkedFile: linked, songID: songID, file: file, isTranscode: isTranscode)
            }
        }
    }

    /// Activates the audio session and loads the item into the engine.
    private func loadEngine(
        token expected: Int,
        source: any ByteSource,
        contentType: String,
        timeBase: TimeInterval,
        at songPosition: TimeInterval,
        delivery: Delivery
    ) async {
        guard isCurrent(expected) else {
            source.close()
            return
        }
        forgetPrepared()
        var playing = isPlayRequested
        if playing {
            do {
                try await activateSessionIfNeeded()
            } catch {
                guard isCurrent(expected) else {
                    source.close()
                    return
                }
                isPlayRequested = false
                playing = false
            }
        }
        guard isCurrent(expected) else {
            source.close()
            return
        }
        playing = isPlayRequested
        currentDelivery = delivery
        currentContentType = contentType
        position = timeBase + songPosition
        positionDate = Date()
        cancelDeactivation()
        phase = playing ? .buffering : .paused
        publishNowPlaying()
        let item = EngineItem(
            token: expected,
            source: source,
            contentType: contentType,
            timeBase: timeBase
        )
        await performEngine { [engine = self.engine] in
            await engine.load(item, at: songPosition, playing: playing)
        }
    }

    // MARK: - Acquisition callbacks

    /// Reacts to the acquisition service's status.
    private func acquisitionChanged(_ status: AcquisitionService.Status) {
        guard currentSong != nil else { return }
        switch status {
        case .idle:
            break
        case .waiting(let acquisition):
            switch phase {
            case .resolving, .waiting, .recovering:
                setPhase(.waiting(acquisition))
            default:
                break
            }
        case .ready(let songID, let mode):
            guard let song = currentSong, songID == song.id, isAwaitingAcquisition else {
                return
            }
            let expected = token
            if mode == .stored {
                reReadStoredFile(token: expected)
            } else {
                Task { [weak self] in
                    await self?.loadGrowing(token: expected)
                }
            }
        case .failed(let songID, let reason, let detail):
            guard let song = currentSong, songID == song.id, isAwaitingAcquisition else {
                return
            }
            finalFailure(token: token, .acquisition(reason: reason, detail: detail))
        case .unauthorized(let songID):
            guard let song = currentSong, songID == song.id, isAwaitingAcquisition else {
                return
            }
            finalFailure(token: token, .playback(.unauthorized))
        }
    }

    /// Reads the song again after a stored acquisition and loads the file.
    private func reReadStoredFile(token expected: Int) {
        guard let song = currentSong else { return }
        acquisitionTask?.cancel()
        acquisitionTask = Task { [weak self] in
            guard let self else { return }
            do {
                let lookup = try await self.rest.song(id: song.id)
                guard self.isCurrent(expected) else { return }
                if let row = lookup?.song {
                    self.onSongRead?(row)
                }
                if let file = lookup?.file {
                    await self.loadStored(file: file, token: expected, at: 0)
                } else {
                    self.finalFailure(token: expected, .acquisition(reason: nil, detail: nil))
                }
            } catch let error as HSError {
                guard self.isCurrent(expected) else { return }
                if error == .unauthorized {
                    self.onUnauthorized?()
                    self.finalFailure(token: expected, .playback(error))
                } else if Self.isTransientLookupError(error) {
                    self.scheduleRecovery(error: error, token: expected, target: .lookup)
                } else {
                    self.finalFailure(token: expected, .playback(error))
                }
            } catch {
                guard self.isCurrent(expected) else { return }
                self.finalFailure(token: expected, .playback(.unreachable))
            }
        }
    }

    /// Whether the current phase is waiting for the acquisition service.
    private var isAwaitingAcquisition: Bool {
        switch phase {
        case .resolving, .waiting:
            return true
        default:
            return false
        }
    }

    // MARK: - Engine events

    /// Consumes engine and session events for the controller's lifetime.
    private func startEventLoops() {
        let engineEvents = engine.events()
        eventTask = Task { [weak self] in
            for await event in engineEvents {
                guard let self else { return }
                self.handleEngineEvent(event)
            }
        }
        let sessionEvents = session.events()
        sessionTask = Task { [weak self] in
            for await event in sessionEvents {
                guard let self else { return }
                self.handleSessionEvent(event)
            }
        }
    }

    /// Handles one engine event.
    private func handleEngineEvent(_ event: EngineEvent) {
        if event.kind == .advanced {
            handleAdvanced(token: event.token)
            return
        }
        if case .failed = event.kind, let song = prepared, event.token == song.token {
            prepared = nil
            prepareTask?.cancel()
            prepareTask = nil
            preparingEntryID = nil
            refusedEntryID = song.entryID
            return
        }
        guard event.token == token else { return }
        switch event.kind {
        case .buffering:
            if isPlayRequested {
                setPhase(.buffering)
            }
        case .playing:
            guard isPlayRequested else { break }
            cancelDeactivation()
            setPhase(.playing)
            resumePosition = nil
            resumeEntryID = nil
            if let song = currentSong {
                reporter.started(token: token, song: song)
            }
        case .paused:
            guard !isPlayRequested else { break }
            if phase != .paused {
                setPhase(.paused)
            }
            notePosition(force: true, sendQueue: true)
            scheduleDeactivation()
        case .position(let value, let receivedValue):
            position = value
            positionDate = Date()
            received = receivedValue
            if awaitsPositionPublish {
                awaitsPositionPublish = false
                publishNowPlaying()
            }
            reporter.moved(token: token, position: value, duration: duration)
            if value > 0 {
                skippedCount = 0
            }
            if streamRetryAttempts > 0, value >= streamRetryPosition + 10 {
                streamRetryAttempts = 0
            }
            notePosition(force: false)
            prepareNextIfNeeded()
        case .duration(let value):
            duration = value
            publishNowPlaying()
            prepareNextIfNeeded()
        case .ended:
            handleEnded(token: event.token)
        case .failed(let error):
            handleEngineFailure(error, token: event.token)
        case .replaced:
            adoptBetterFile()
        case .advanced:
            break
        }
    }

    // MARK: - Prepared next song

    /// A fresh token for a song or a prepared item.
    private func nextToken() -> Int {
        issuedTokens += 1
        return issuedTokens
    }

    /// The queue entry that follows the current one, when one can be prepared.
    private var upcomingEntry: QueueEntry? {
        guard let index = queue.currentIndex, queue.entries.indices.contains(index) else {
            return nil
        }
        if repeatMode == .one {
            return queue.entries[index]
        }
        if let next = nextIndex(after: index) {
            return queue.entries[next]
        }
        if repeatMode == .all {
            // At the end the order is drawn again when shuffled, so nothing can be prepared.
            if isShuffled { return nil }
            if playability.isServerReachable() { return queue.entries[0] }
            return queue.entries.first { playability.canPlay($0.song) }
        }
        return nil
    }

    /// Prepares the next song in the engine when the current song is near its end.
    private func prepareNextIfNeeded() {
        guard currentSong != nil, let entry = upcomingEntry else { return }
        guard currentDelivery == .raw || currentDelivery == .transcode else { return }
        guard let total = duration, total > 0 else { return }
        guard total - position <= Self.prepareLead else { return }
        guard prepared?.entryID != entry.id, preparingEntryID != entry.id, refusedEntryID != entry.id else {
            return
        }
        let song = entry.song
        let preparedToken = nextToken()
        preparingEntryID = entry.id
        prepareTask?.cancel()
        prepareTask = Task { [weak self] in
            await self?.prepare(song: song, entryID: entry.id, token: preparedToken)
        }
    }

    /// Looks up one song's stored file and hands it to the engine as the next item.
    ///
    /// - Parameters:
    ///   - song: The song to prepare.
    ///   - entryID: The id of its queue entry.
    ///   - preparedToken: The token the engine reports when the song starts.
    private func prepare(song: Song, entryID: Int, token preparedToken: Int) async {
        if let kept = await songFiles.kept(songID: song.id) {
            guard !Task.isCancelled, preparingEntryID == entryID, upcomingEntry?.id == entryID else { return }
            if let playable = try? makeKeptSource(for: kept, at: 0) {
                guard !Task.isCancelled, preparingEntryID == entryID, upcomingEntry?.id == entryID else {
                    playable.source.close()
                    return
                }
                preparingEntryID = nil
                prepareTask = nil
                prepared = PreparedSong(
                    token: preparedToken,
                    entryID: entryID,
                    song: song,
                    file: kept.file,
                    delivery: .raw,
                    contentType: playable.contentType,
                    limitsToStereo: playable.limitsToStereo,
                    kept: kept
                )
                let item = EngineItem(token: preparedToken, source: playable.source, contentType: playable.contentType, timeBase: 0)
                await performEngine { [engine = self.engine] in
                    await engine.setNext(item)
                }
                checkPreparedKept(kept, entryID: entryID)
                return
            }
        }
        do {
            let lookup = try await rest.song(id: song.id)
            guard !Task.isCancelled, preparingEntryID == entryID, upcomingEntry?.id == entryID else { return }
            if let row = lookup?.song {
                onSongRead?(row)
            }
            guard let file = lookup?.file else {
                preparingEntryID = nil
                prepareTask = nil
                refusedEntryID = entryID
                return
            }
            let playable = try makeSource(for: file, songID: song.id, at: 0)
            guard !Task.isCancelled, preparingEntryID == entryID, upcomingEntry?.id == entryID else {
                playable.source.close()
                return
            }
            preparingEntryID = nil
            prepareTask = nil
            prepared = PreparedSong(
                token: preparedToken,
                entryID: entryID,
                song: song,
                file: file,
                delivery: playable.delivery,
                contentType: playable.contentType,
                limitsToStereo: playable.limitsToStereo,
                kept: nil
            )
            let item = EngineItem(
                token: preparedToken,
                source: playable.source,
                contentType: playable.contentType,
                timeBase: playable.timeBase
            )
            await performEngine { [engine = self.engine] in
                await engine.setNext(item)
            }
        } catch let error as HSError {
            guard !Task.isCancelled, preparingEntryID == entryID else { return }
            preparingEntryID = nil
            prepareTask = nil
            if error == .unauthorized {
                onUnauthorized?()
            }
            refusedEntryID = entryID
        } catch {
            guard !Task.isCancelled, preparingEntryID == entryID else { return }
            preparingEntryID = nil
            prepareTask = nil
            refusedEntryID = entryID
        }
    }

    /// Handles the engine moving on to the next prepared song by itself.
    private func handleAdvanced(token newToken: Int) {
        if let song = prepared, song.token == newToken {
            adoptPrepared(song)
        } else if newToken == withdrawnToken {
            withdrawnToken = nil
            handleEnded(token: token)
        }
    }

    /// Takes over the prepared song that the engine started without a gap.
    private func adoptPrepared(_ song: PreparedSong) {
        guard let index = index(ofEntry: song.entryID) else {
            // The entry left the queue just before the engine started it: treat the old song as ended.
            prepared = nil
            preparingEntryID = nil
            handleEnded(token: token)
            return
        }
        prepared = nil
        preparingEntryID = nil
        prepareTask?.cancel()
        prepareTask = nil
        refusedEntryID = nil
        forgetBetterFile()
        reporter.finished(position: duration ?? position)
        origin = .advanced
        skippedCount = 0
        queue.currentIndex = index
        let adopted = queue.entries[index].song
        revealStationEntry(song.entryID)
        token = song.token
        currentSong = adopted
        currentDelivery = song.delivery
        currentContentType = song.contentType
        limitsToStereo = song.limitsToStereo
        file = song.file
        loadedFile = song.kept?.isTranscode == true ? nil : song.file
        currentKept = song.kept
        currentAcquisitionRetry = false
        streamRetryAttempts = 0
        streamRetryPosition = 0
        rawFallbackUsed = false
        sourceRevision = connectionRevision
        position = 0
        positionDate = Date()
        received = nil
        duration = song.song.duration
        if isPlayRequested {
            cancelDeactivation()
            reporter.started(token: token, song: song.song)
        }
        publishNowPlaying()
        reportQueue()
        notifyQueueMoved()
        prepareNextIfNeeded()
        maintainStation()
    }

    /// Forgets the prepared next song and a better file, because loading or stopping clears the engine.
    private func forgetPrepared() {
        forgetBetterFile()
        prepareTask?.cancel()
        prepareTask = nil
        preparingEntryID = nil
        prepared = nil
        withdrawnToken = nil
    }

    /// Removes the prepared next song from the engine, because it no longer follows the current one.
    private func withdrawPrepared() {
        prepareTask?.cancel()
        prepareTask = nil
        preparingEntryID = nil
        guard let song = prepared else { return }
        prepared = nil
        withdrawnToken = song.token
        enqueueEngine { [engine = self.engine] in
            await engine.setNext(nil)
        }
    }

    /// Withdraws the prepared song and prepares another after a change of the play order.
    private func upcomingChanged() {
        withdrawPrepared()
        refusedEntryID = nil
        prepareNextIfNeeded()
        notifyQueueMoved()
    }

    /// Handles the end of a source.
    private func handleEnded(token expected: Int) {
        guard isCurrent(expected), let song = currentSong else { return }
        if currentDelivery == .growing {
            let total = song.duration ?? duration
            if let total, position < total - Self.earlyEndTolerance {
                duration = total
                handleEngineFailure(.unreachable, token: expected)
                return
            }
        }
        reporter.finished(position: duration ?? position)
        origin = .advanced
        if repeatMode == .one {
            isPlayRequested = true
            startCurrentSong(acquisitionRetry: false)
        } else if let index = queue.currentIndex, let next = nextIndex(after: index) {
            queue.currentIndex = next
            isPlayRequested = true
            startCurrentSong(acquisitionRetry: false)
        } else if repeatMode == .all {
            wrapToStart()
        } else if canFindSongs {
            findSongs()
        } else if !startWaitingPick() {
            endPlayback()
        }
    }

    /// Handles an engine failure with the raw fallback, growing check and retry rules.
    private func handleEngineFailure(_ error: HSError, token expected: Int) {
        guard isCurrent(expected) else { return }
        if error == .unauthorized {
            if sourceRevision < connectionRevision {
                if currentDelivery == .growing {
                    checkStoredAfterGrowingFailure(error: error, token: expected)
                } else {
                    recoveryTask?.cancel()
                    recoveryTask = Task { [weak self] in
                        await self?.reloadAtCurrentPosition(token: expected)
                    }
                }
                return
            }
            onUnauthorized?()
            finalFailure(token: expected, .playback(error))
            return
        }
        if let kept = currentKept, error == .decoding {
            // The kept copy cannot be decoded: remove it and load the stored file from the server at the same place.
            currentKept = nil
            let target = position
            recoveryTask?.cancel()
            recoveryTask = Task { [weak self] in
                guard let self else { return }
                await self.songFiles.unreadable(songID: kept.songID, fileName: kept.fileName)
                await self.loadStored(file: kept.file, token: expected, at: target)
            }
            return
        }
        if error == .sourceReplaced {
            // The server's file changed while it was being received: look the song up again before any more arrives.
            recoveryTask?.cancel()
            recoveryTask = Task { [weak self] in
                await self?.resolveAgain(token: expected)
            }
            return
        }
        if currentDelivery == .raw, error == .decoding, !rawFallbackUsed {
            rawFallbackUsed = true
            let target = position
            recoveryTask?.cancel()
            recoveryTask = Task { [weak self] in
                await self?.reloadAsTranscode(at: target, token: expected)
            }
            return
        }
        if currentDelivery == .growing {
            checkStoredAfterGrowingFailure(error: error, token: expected)
            return
        }
        scheduleRecovery(error: error, token: expected, target: .current)
    }

    /// Looks a changed song up again and loads it at the current position.
    ///
    /// - Parameter expected: The token of the current song.
    private func resolveAgain(token expected: Int) async {
        guard isCurrent(expected), let song = currentSong else { return }
        let target = position
        do {
            let lookup = try await rest.song(id: song.id)
            guard isCurrent(expected) else { return }
            if let row = lookup?.song {
                onSongRead?(row)
            }
            if let file = lookup?.file {
                await loadStored(file: file, token: expected, at: target)
            } else if currentDelivery == .growing {
                await loadGrowing(token: expected)
            } else {
                scheduleRecovery(error: .notFound, token: expected, target: .lookup)
            }
        } catch let error as HSError {
            guard isCurrent(expected) else { return }
            if error == .unauthorized {
                onUnauthorized?()
                finalFailure(token: expected, .playback(error))
            } else {
                scheduleRecovery(error: error, token: expected, target: .lookup)
            }
        } catch {
            guard isCurrent(expected) else { return }
            scheduleRecovery(error: .unreachable, token: expected, target: .lookup)
        }
    }

    /// Reloads the song as a transcode starting at a position.
    private func reloadAsTranscode(at target: TimeInterval, token expected: Int) async {
        guard isCurrent(expected), let song = currentSong else { return }
        let target = transcodeStart(target, limitsToStereo: limitsToStereo)
        do {
            let source = try makeLinearSource(
                songID: song.id,
                delivery: .transcode,
                offset: target,
                limitsToStereo: limitsToStereo,
                file: file
            )
            guard isCurrent(expected) else { source.close(); return }
            currentKept = nil
            sourceRevision = connectionRevision
            await loadEngine(
                token: expected,
                source: source,
                contentType: FormatPolicy.transcodedContentType,
                timeBase: target,
                at: 0,
                delivery: .transcode
            )
        } catch let error as HSError {
            guard isCurrent(expected) else { return }
            finalFailure(token: expected, .playback(error))
        } catch {
            guard isCurrent(expected) else { return }
            finalFailure(token: expected, .playback(.invalid(detail: "Could not create the audio file.")))
        }
    }

    /// Checks whether a failed growing stream has a stored file now.
    private func checkStoredAfterGrowingFailure(error streamingError: HSError, token expected: Int) {
        guard let song = currentSong else { return }
        growingTask?.cancel()
        growingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let lookup = try await self.rest.song(id: song.id)
                guard self.isCurrent(expected) else { return }
                if let row = lookup?.song {
                    self.onSongRead?(row)
                }
                if let file = lookup?.file {
                    // A better file that was on its way names the moment in the stored file this one is at.
                    let shift = self.betterFile?.shift ?? 0
                    await self.loadStored(file: file, token: expected, at: max(0, self.position + shift))
                } else {
                    self.scheduleRecovery(error: streamingError, token: expected, target: .growingFromStart)
                }
            } catch let lookupError as HSError {
                guard self.isCurrent(expected) else { return }
                if lookupError == .unauthorized {
                    self.onUnauthorized?()
                    self.finalFailure(token: expected, .playback(lookupError))
                    return
                }
                self.scheduleRecovery(error: streamingError, token: expected, target: .growingFromStart)
            } catch {
                guard self.isCurrent(expected) else { return }
                self.scheduleRecovery(error: streamingError, token: expected, target: .growingFromStart)
            }
        }
    }

    /// The first entry after the current one whose song is on the phone.
    ///
    /// - Returns: The entry's index, or nil when none is on the phone.
    private func laterOnPhoneIndex() -> Int? {
        guard let index = queue.currentIndex else { return nil }
        return queue.entries.indices.dropFirst(index + 1).first {
            playability.isOnPhone(queue.entries[$0].song.id)
        }
    }

    /// Whether a lookup error means the server could not be reached.
    ///
    /// - Parameter error: The lookup's error.
    /// - Returns: True when the device is offline or the server did not answer.
    private static func isUnreachableLookupError(_ error: HSError) -> Bool {
        switch error {
        case .offline, .unreachable, .untrustedCertificate:
            return true
        default:
            return false
        }
    }

    /// Whether a song lookup error should be retried instead of failing.
    private static func isTransientLookupError(_ error: HSError) -> Bool {
        switch error {
        case .offline, .unreachable, .unavailable, .server:
            return true
        default:
            return false
        }
    }

    /// Enters `recovering` and schedules the next load or lookup.
    private func scheduleRecovery(error: HSError, token expected: Int, target: RecoveryTarget) {
        guard isCurrent(expected), let song = currentSong else { return }
        if isConnectionChanging {
            // The connection is moving to another address: keep the place and try again after.
            storedRecovery = (error, expected, target)
            return
        }
        if target == .growingCheck {
            checkStoredAfterGrowingFailure(error: error, token: expected)
            return
        }
        if streamRetryAttempts >= 2 {
            finalFailure(token: expected, .playback(error))
            return
        }
        let delay: TimeInterval = streamRetryAttempts == 0 ? 0.5 : 2.0
        streamRetryAttempts += 1
        streamRetryPosition = target == .current ? position : 0
        setPhase(.recovering)
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: delay)
            } catch {
                return
            }
            guard self.isCurrent(expected), case .recovering = self.phase else { return }
            switch target {
            case .current:
                await self.reloadAtCurrentPosition(token: expected)
            case .growingFromStart:
                await self.loadGrowing(token: expected)
            case .growingCheck:
                break
            case .lookup:
                self.setPhase(.resolving)
                await self.resolve(song: song, token: expected)
            }
        }
    }

    /// Runs a recovery error kept while the connection was replaced.
    private func runStoredRecovery() {
        guard let stored = storedRecovery else { return }
        storedRecovery = nil
        guard isCurrent(stored.token) else { return }
        scheduleRecovery(error: stored.error, token: stored.token, target: stored.target)
    }

    /// Reloads the current source at the current position.
    private func reloadAtCurrentPosition(token expected: Int) async {
        guard isCurrent(expected), let song = currentSong else { return }
        let target = position
        switch currentDelivery {
        case .raw:
            if let kept = currentKept {
                if let playable = try? makeKeptSource(for: kept, at: target) {
                    sourceRevision = connectionRevision
                    await loadEngine(
                        token: expected,
                        source: playable.source,
                        contentType: playable.contentType,
                        timeBase: 0,
                        at: target,
                        delivery: .raw
                    )
                    return
                }
                // The kept file is gone: play the stored file from the server again, raw or transcoded as it needs.
                currentKept = nil
                await songFiles.unreadable(songID: kept.songID, fileName: kept.fileName)
                await loadStored(file: kept.file, token: expected, at: target)
                return
            }
            guard let contentType = currentContentType else {
                await reloadAsTranscode(at: target, token: expected)
                return
            }
            do {
                let source = try makeRangedSource(songID: song.id, file: file)
                guard isCurrent(expected) else { source.close(); return }
                currentKept = nil
                sourceRevision = connectionRevision
                await loadEngine(
                    token: expected,
                    source: source,
                    contentType: contentType,
                    timeBase: 0,
                    at: target,
                    delivery: .raw
                )
            } catch let error as HSError {
                guard isCurrent(expected) else { return }
                finalFailure(token: expected, .playback(error))
            } catch {
                guard isCurrent(expected) else { return }
                finalFailure(token: expected, .playback(.invalid(detail: "Could not create the audio file.")))
            }
        case .transcode:
            await reloadAsTranscode(at: target, token: expected)
        case .growing, .none:
            await loadGrowing(token: expected)
        }
    }

    // MARK: - Seeking

    /// Performs a seek, reloading a transcode or clamping a growing stream.
    private func performSeek(to requested: TimeInterval, token expected: Int) async {
        guard isCurrent(expected) else { return }
        var target = requested
        if currentDelivery == .growing {
            let end = received ?? 0
            if target > end {
                target = max(0, end - 1)
            }
        }
        let adoptedBefore = adoptedFiles
        let ok = await performEngine { [engine = self.engine] in
            await engine.seek(to: target, token: expected)
        }
        guard isCurrent(expected) else { return }
        if ok {
            // A seek can move the song over to its better file; that file reports its own position.
            if adoptedFiles == adoptedBefore {
                position = target
                positionDate = Date()
                publishNowPlaying()
                notePosition(force: true)
            }
            return
        }
        switch currentDelivery {
        case .transcode:
            await reloadAsTranscode(at: target, token: expected)
        case .growing:
            let fallback = max(0, (received ?? 0) - 1)
            if fallback != target {
                let retryOK = await performEngine { [engine = self.engine] in
                    await engine.seek(to: fallback, token: expected)
                }
                guard isCurrent(expected) else { return }
                if retryOK, adoptedFiles == adoptedBefore {
                    position = fallback
                    positionDate = Date()
                    publishNowPlaying()
                    notePosition(force: true)
                }
            }
        case .raw, .none:
            break
        }
    }

    // MARK: - Session events

    /// Handles one audio session event.
    private func handleSessionEvent(_ event: AudioSessionEvent) {
        switch event {
        case .interrupted:
            sessionActive = false
            cancelStationStart()
            wasPlayingBeforeInterruption = isPlayRequested
            isPlayRequested = false
            if phase == .playing || phase == .buffering {
                setPhase(.paused)
                reporter.paused(position: position)
                enqueueEngine { [engine = self.engine] in
                    await engine.pause()
                }
                scheduleDeactivation()
            }
        case .resumeRecommended(let shouldResume):
            if shouldResume, wasPlayingBeforeInterruption {
                wasPlayingBeforeInterruption = false
                play()
            } else if !shouldResume {
                wasPlayingBeforeInterruption = false
            }
        case .outputLost:
            cancelStationStart()
            wasPlayingBeforeInterruption = false
            isPlayRequested = false
            if phase == .playing || phase == .buffering {
                setPhase(.paused)
                reporter.paused(position: position)
                enqueueEngine { [engine = self.engine] in
                    await engine.pause()
                }
                scheduleDeactivation()
            }
        case .servicesReset:
            sessionActive = false
            guard currentSong != nil else { break }
            enqueueEngine { [engine = self.engine] in
                await engine.reset()
            }
            switch phase {
            case .playing, .buffering, .paused:
                let expected = token
                recoveryTask?.cancel()
                recoveryTask = Task { [weak self] in
                    await self?.reloadAtCurrentPosition(token: expected)
                }
            default:
                break
            }
        }
    }

    /// Activates the audio session the first time a load plays.
    private func activateSessionIfNeeded() async throws {
        guard !sessionActive else { return }
        try await session.activate()
        sessionActive = true
    }

    /// Schedules audio session deactivation after 60 seconds paused.
    private func scheduleDeactivation() {
        deactivationTask?.cancel()
        deactivationTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: 60)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            guard !self.isPlayRequested else { return }
            switch self.phase {
            case .paused, .failed:
                break
            default:
                return
            }
            if self.sessionActive {
                self.sessionActive = false
                self.session.deactivate()
            }
            self.deactivationTask = nil
        }
    }

    /// Cancels a pending audio session deactivation.
    private func cancelDeactivation() {
        deactivationTask?.cancel()
        deactivationTask = nil
    }

    // MARK: - Failure and end handling

    /// Skips an automatically reached song when it may be, then fails for good.
    private func finalFailure(token expected: Int, _ failure: PlaybackFailure) {
        guard isCurrent(expected) else { return }
        if failure == .playback(.unauthorized), isConnectionChanging {
            // The key is being replaced: keep the place and try again once the new connection is in place.
            let target: RecoveryTarget
            switch currentDelivery {
            case nil:
                target = .lookup
            case .growing:
                target = .growingCheck
            case .raw, .transcode:
                target = .current
            }
            storedRecovery = (.unauthorized, expected, target)
            return
        }
        if origin == .advanced, skippedCount < 3, hasNext, isPlayRequested,
           failure != .playback(.unauthorized) {
            skippedCount += 1
            next()
            return
        }
        reporter.finished(position: position)
        token = nextToken()
        cancelTasks()
        forgetPrepared()
        acquisition.clear()
        enqueueEngine { [engine = self.engine] in
            await engine.stop()
        }
        isPlayRequested = false
        received = nil
        setPhase(.failed(failure))
        scheduleDeactivation()
    }

    /// Ends playback at the end of the queue or on stop.
    private func endPlayback() {
        reporter.finished(position: position)
        reporter.queueChanged(current: nil, next: [])
        token = nextToken()
        cancelTasks()
        forgetPrepared()
        acquisition.clear()
        enqueueEngine { [engine = self.engine] in
            await engine.stop()
        }
        currentSong = nil
        currentDelivery = nil
        currentContentType = nil
        loadedFile = nil
        currentKept = nil
        awaitsPositionPublish = false
        phase = .idle
        position = 0
        positionDate = Date()
        received = nil
        isPlayRequested = false
        resumePosition = nil
        resumeEntryID = nil
        notePosition(force: true, sendQueue: true)
        if let stored = storedQueue() {
            queueKeeper.queueChanged(stored, seconds: position)
        }
        publishNowPlaying()
        notifyQueueMoved()
        cancelDeactivation()
        if sessionActive {
            sessionActive = false
            session.deactivate()
        }
    }

    /// Whether the queue has a song after the current one.
    private var hasNext: Bool {
        guard let index = queue.currentIndex else { return false }
        if nextIndex(after: index) != nil { return true }
        if repeatMode == .all, queue.entries.count > 1 {
            if playability.isServerReachable() { return true }
            let wrapped = isShuffled ? (unshuffled ?? queue.entries) : queue.entries
            if wrapped.contains(where: { playability.canPlay($0.song) }) { return true }
        }
        return canFindSongs
    }

    /// Resumes a paused engine.
    private func resume() {
        let expected = token
        isPlayRequested = true
        cancelDeactivation()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.activateSessionIfNeeded()
            } catch {
                guard self.token == expected else { return }
                self.isPlayRequested = false
                self.setPhase(.paused)
                return
            }
            guard self.token == expected, self.isPlayRequested else { return }
            self.setPhase(.playing)
            self.enqueueEngine { [engine = self.engine] in
                await engine.play()
            }
        }
    }

    /// Abandons a tracked acquisition unless its song is still the current
    /// song, the next song or the waiting pick's song.
    private func abandonAcquisition(_ acquisitionID: String, songID: String) {
        guard !acquisitionID.isEmpty else { return }
        guard !isWantedDownload(songID) else { return }
        let currentID = queue.current?.id
        let nextID: String? = {
            guard let index = queue.currentIndex, queue.entries.indices.contains(index) else { return nil }
            let next = index + 1
            return queue.entries.indices.contains(next) ? queue.entries[next].song.id : nil
        }()
        let waitingID = pendingPick.flatMap { $0.isFailed ? nil : $0.songID }
        guard songID != currentID, songID != nextID, songID != waitingID else { return }
        let client = rest
        Task {
            _ = try? await client.abandonAcquisition(id: acquisitionID)
        }
    }

    // MARK: - Helpers

    /// Builds queue entries with fresh ids for songs.
    ///
    /// - Parameter songs: The songs in order.
    /// - Returns: One entry per song, each with an id never used before.
    private func makeEntries(_ songs: [Song], isStation: Bool = false) -> [QueueEntry] {
        songs.map { song in
            nextEntryID += 1
            return QueueEntry(id: nextEntryID, song: song, isStation: isStation)
        }
    }

    /// The index of a queue entry, when it is still in the queue.
    ///
    /// - Parameter id: The entry's id.
    /// - Returns: Its index, or nil when it left the queue.
    private func index(ofEntry id: Int) -> Int? {
        queue.entries.firstIndex { $0.id == id }
    }

    /// Tells the listener which song plays now and which one follows it.
    private func notifyQueueMoved() {
        onQueueMoved?(queue.current, upcomingEntry?.song)
    }

    /// Whether a generation token still belongs to the current song.
    private func isCurrent(_ expected: Int) -> Bool {
        expected == token && currentSong != nil
    }

    /// Declares the current and upcoming songs of the queue to the server.
    private func reportQueue() {
        if let stored = storedQueue() {
            queueKeeper.queueChanged(stored, seconds: position)
        }
        guard let index = queue.currentIndex, queue.entries.indices.contains(index) else {
            reporter.queueChanged(current: nil, next: [])
            return
        }
        let current = queue.entries[index].song.id
        let following = queue.entries[(index + 1)...].map(\.song.id)
        reporter.queueChanged(current: current, next: following)
    }

    /// Cancels every per-song task.
    private func cancelTasks() {
        resolveTask?.cancel()
        resolveTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        keptCheckTask?.cancel()
        keptCheckTask = nil
        growingTask?.cancel()
        growingTask = nil
        betterFileTask?.cancel()
        betterFileTask = nil
        acquisitionTask?.cancel()
        acquisitionTask = nil
        deactivationTask?.cancel()
        deactivationTask = nil
    }

    /// Assigns a phase and publishes the change when it differs.
    private func setPhase(_ newPhase: Phase) {
        if phase != newPhase {
            if newPhase == .playing {
                // The position stood still until now.
                positionDate = Date()
            }
            phase = newPhase
            publishNowPlaying()
        }
    }

    /// Publishes the current Now Playing state.
    private func publishNowPlaying() {
        guard let song = currentSong, phase != .idle else {
            media.publish(nil)
            return
        }
        let nowPlayingPhase: NowPlayingPhase
        switch phase {
        case .playing:
            nowPlayingPhase = .playing
        case .paused, .failed:
            nowPlayingPhase = .paused
        default:
            nowPlayingPhase = .buffering
        }
        var artworkClosure: (@Sendable () async -> Data?)?
        if let provider = artworkProvider {
            let songID = song.id
            artworkClosure = { await provider(songID, 600) }
        }
        media.publish(NowPlayingState(
            song: song,
            phase: nowPlayingPhase,
            position: position,
            duration: duration,
            date: Date(),
            isShuffled: isShuffled,
            repeatMode: repeatMode,
            allowsShuffle: allowsShuffle,
            allowsRepeatAll: allowsRepeatAll,
            commandRevision: commandRevision,
            artwork: artworkClosure
        ))
    }

    /// Enqueues an engine operation behind the previous one.
    private func enqueueEngine(_ operation: @escaping @MainActor () async -> Void) {
        let previous = engineChain
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        engineChain = Task { @MainActor in
            await task.value
        }
    }

    /// Runs an engine operation behind the previous one and returns its result.
    private func performEngine<T: Sendable>(
        _ operation: @escaping @MainActor () async -> T
    ) async -> T {
        let previous = engineChain
        let task = Task { @MainActor in
            await previous?.value
            return await operation()
        }
        engineChain = Task { @MainActor in
            _ = await task.value
        }
        return await task.value
    }
}

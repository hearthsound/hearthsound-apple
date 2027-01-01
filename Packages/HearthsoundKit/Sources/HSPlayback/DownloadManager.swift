// SPDX-License-Identifier: MPL-2.0
// DownloadManager: owns what the listener wants downloaded, follows transfers and keeps files in step.
import Foundation
import HSEvents
import HSModel
import HSRestAPI
import HSStore
import HSTransport
import Observation

/// One song being downloaded or waiting to download.
@MainActor
@Observable
package final class DownloadItem {
    /// Where the song is in the download.
    package enum State: Equatable, Sendable {
        /// Waiting to start for the stated reason, or for none.
        case waiting(DownloadWait?)
        /// The server is fetching the song before it can be downloaded.
        case fetching(percent: Int?)
        /// A transfer is running.
        case downloading(fraction: Double?)
        /// The download failed.
        case failed(DownloadFailure)
    }

    /// The song's current state.
    package var state: State

    /// Creates an item in a state.
    ///
    /// - Parameter state: The initial state.
    package init(state: State) {
        self.state = state
    }
}

/// How far one source's download is.
package struct DownloadSummary: Equatable, Sendable {
    /// How many songs the source wants.
    package let total: Int
    /// How many are downloaded.
    package let done: Int
    /// How many failed.
    package let failed: Int
    /// Why the unfinished songs wait, when they wait.
    package let wait: DownloadWait?
    /// The average progress of running transfers, when any run.

    package let fraction: Double?

    /// Creates a summary.
    package init(
        total: Int = 0,
        done: Int = 0,
        failed: Int = 0,
        wait: DownloadWait? = nil,
        fraction: Double? = nil
    ) {
        self.total = total
        self.done = done
        self.failed = failed
        self.wait = wait
        self.fraction = fraction
    }

    /// Whether everything is downloaded.
    package var isComplete: Bool {
        total > 0 && done == total
    }
}

/// Owns the download sources, the files wanted on the phone and their transfers.
///
/// The library store is the only record of what is wanted and what arrived;
/// the manager reconciles that record with the files on disk and the running
/// transfers in one serialized pass, and starts, cancels and finishes work from it.
@MainActor
@Observable
package final class DownloadManager {
    /// Setting key holding a counter raised when the connection is replaced.
    package nonisolated static let revisionKey = "downloadRevision"
    /// Setting key remembering that the downloads folder may hold finished files of a replaced database.
    package nonisolated static let recoveryKey = "downloadsToRecover"
    /// Setting key holding the download quality.
    package nonisolated static let qualityKey = "downloadQuality"
    /// Setting key holding whether downloads may use cellular data.
    package nonisolated static let cellularKey = "downloadCellular"
    /// Setting key holding the download limit in bytes.
    package nonisolated static let limitKey = "downloadLimit"
    /// Setting key holding when the daily fetch quota may be tried again, in unix milliseconds.
    package nonisolated static let quotaKey = "downloadQuotaAt"

    /// Unfinished songs by song id. Progress changes redraw one row.
    package private(set) var items: [String: DownloadItem] = [:]
    /// The ids of songs whose download is finished.
    package private(set) var done: Set<String> = []
    /// The song ids each source wants, in list order.
    package private(set) var sources: [DownloadSource: [String]] = [:]
    /// Whether the server refused downloads for this account during this session.
    package private(set) var isRefused = false
    /// Called when a transfer finds the key is not accepted any more.
    package var onUnauthorized: (() -> Void)?
    /// Called after a song's download finishes, for covers and lyrics.
    package var onFinished: ((String) -> Void)?
    /// Reads one list from the server, for the album refresh on connecting.
    package var readList: ((SongCollection) async -> HSError?)?
    /// Whether the account may download.
    package var canDownload: Bool
    /// Whether the account may ask the server to fetch songs.
    package var canAcquire: Bool

    private let library: LibraryStore
    private let files: SongFiles
    private let transfers: any DownloadTransferring
    private var rest: RestClient
    private let clock: any HSTiming
    private var revision: Int
    private var networkPath = NetworkPath(isSatisfied: true, isExpensive: false)
    private var isStopped = false
    private var isReconciling = false
    private var reconcileAgain = false
    private var pendingAllowRetry = false
    private var needsRecovery = false
    private var hasRecovered = false
    private var eventTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private var reconcileWaiters: [CheckedContinuation<Void, Never>] = []
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    /// Creates the download manager for one account.
    ///
    /// - Parameters:
    ///   - library: The library store holding sources, attempts and finished rows.
    ///   - files: The file owner for the downloads folder.
    ///   - transfers: The runner for background transfers.
    ///   - rest: The REST client used for lookups and transfer requests.
    ///   - clock: The timing clock for quota waits.
    ///   - canDownload: Whether the account may download.
    ///   - canAcquire: Whether the account may ask the server to fetch songs.
    package init(
        library: LibraryStore,
        files: SongFiles,
        transfers: any DownloadTransferring,
        rest: RestClient,
        clock: any HSTiming = SystemTiming(),
        canDownload: Bool,
        canAcquire: Bool
    ) {
        self.library = library
        self.files = files
        self.transfers = transfers
        self.rest = rest
        self.clock = clock
        self.canDownload = canDownload
        self.canAcquire = canAcquire
        self.revision = library.setting(Int.self, key: Self.revisionKey) ?? 0
        let pendingRecovery = library.setting(Bool.self, key: Self.recoveryKey) ?? false
        self.needsRecovery = library.wasRecreated || pendingRecovery
        if needsRecovery {
            Task { [weak self] in
                await self?.library.setSetting(true, key: Self.recoveryKey)
            }
        }
        let events = transfers.events()
        eventTask = Task { [weak self] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                await self.handle(event)
            }
        }
        let state = library.downloadState()
        stateTask = Task { [weak self] in
            for await snapshot in state {
                guard let self, !Task.isCancelled else { return }
                self.apply(snapshot)
            }
        }
        if !library.isInMemory {
            requestReconcile()
        }
    }

    // MARK: - Queries

    /// The sources that want a song.
    ///
    /// - Parameter songID: The song's client id.
    /// - Returns: Every source holding the song, in key order.
    package func holders(of songID: String) -> [DownloadSource] {
        sources.keys.filter { sources[$0]?.contains(songID) == true }.sorted { $0.key < $1.key }
    }

    /// Whether any source wants a song downloaded.
    ///
    /// - Parameter songID: The song's client id.
    /// - Returns: True when the song is wanted.
    package func isWanted(_ songID: String) -> Bool {
        sources.values.contains { $0.contains(songID) }
    }

    /// How far one source's download is.
    ///
    /// - Parameter source: The source.
    /// - Returns: The counts, wait reason and running progress.
    package func summary(of source: DownloadSource) -> DownloadSummary {
        let ids = sources[source] ?? []
        var doneCount = 0
        var failed = 0
        var wait: DownloadWait?
        var fractions: [Double] = []
        for id in ids {
            if done.contains(id) {
                doneCount += 1
                continue
            }
            guard let item = items[id] else { continue }
            switch item.state {
            case .waiting(let reason):
                if wait == nil { wait = reason ?? .server }
            case .fetching:
                if wait == nil { wait = .server }
            case .downloading(let fraction):
                fractions.append(fraction ?? 0)
            case .failed:
                failed += 1
            }
        }
        let average = fractions.isEmpty ? nil : fractions.reduce(0, +) / Double(fractions.count)
        return DownloadSummary(total: ids.count, done: doneCount, failed: failed, wait: wait, fraction: average)
    }

    // MARK: - Changes from the listener

    /// Wants every song of a list downloaded.
    ///
    /// - Parameters:
    ///   - source: The list.
    ///   - songs: The songs in list order.
    package func add(_ source: DownloadSource, songs: [Song]) {
        guard canDownload, !isStopped, !library.isInMemory else { return }
        Task { [weak self] in
            guard let self else { return }
            areSourceWritesBlocked: do {
                do {
                    try await self.library.saveDownloadSource(key: source.key, songs: songs)
                } catch {
                    break areSourceWritesBlocked
                }
                self.requestReconcile()
            }
        }
    }

    /// Wants one song downloaded on its own.
    ///
    /// - Parameter song: The song.
    package func add(song: Song) {
        guard canDownload, !isStopped, !library.isInMemory else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.library.addDownloadSong(key: DownloadSource.songs.key, song: song)
            } catch {
                return
            }
            self.requestReconcile()
        }
    }

    /// Stops downloading a list and deletes its files at once unless another source still wants them.
    ///
    /// - Parameter source: The list to stop.
    package func remove(_ source: DownloadSource) {
        guard !isStopped else { return }
        Task { [weak self] in
            guard let self else { return }
            let dbSources: [DownloadSourceRow]
            do {
                dbSources = try self.library.downloadSources()
                try await self.library.removeDownloadSource(key: source.key)
            } catch {
                return
            }
            let otherHeld = Set(dbSources.filter { $0.key != source.key }.flatMap(\.songIDs))
            let owned = dbSources.first { $0.key == source.key }?.songIDs ?? []
            let drop = owned.filter { !otherHeld.contains($0) }
            await self.removeFilesNow(drop)
            self.requestReconcile()
        }
    }

    /// Stops downloading one song and deletes its file at once unless another source still wants it.
    ///
    /// - Parameter songID: The song's client id.
    package func remove(songID: String) {
        guard !isStopped else { return }
        Task { [weak self] in
            guard let self else { return }
            let dbSources: [DownloadSourceRow]
            do {
                dbSources = try self.library.downloadSources()
            } catch {
                return
            }
            let songKey = DownloadSource.songs.key
            let otherHeld = Set(dbSources.filter { $0.key != songKey }.flatMap(\.songIDs))
            if let row = dbSources.first(where: { $0.key == songKey }), row.songIDs.contains(songID) {
                let remaining = row.songIDs.filter { $0 != songID }
                do {
                    if remaining.isEmpty {
                        try await self.library.removeDownloadSource(key: songKey)
                    } else {
                        try await self.library.setDownloadSongs(key: songKey, songIDs: remaining, checkedAt: row.checkedAt)
                    }
                } catch {
                    return
                }
            }
            if !otherHeld.contains(songID) {
                await self.removeFilesNow([songID])
            }
            self.requestReconcile()
        }
    }

    /// Tries again every song of a list that failed or waited for the quota.
    ///
    /// - Parameter source: The list to retry.
    package func retry(_ source: DownloadSource) {
        guard !isStopped else { return }
        isRefused = false
        Task { [weak self] in
            guard let self else { return }
            await self.library.setSetting(0, key: Self.quotaKey)
            let ids = self.sources[source] ?? []
            for id in ids {
                if let item = self.items[id] {
                    switch item.state {
                    case .failed, .waiting(.quota), .waiting(.server):
                        self.items.removeValue(forKey: id)
                    default:
                        break
                    }
                }
                if let attempt = try? self.library.attempt(songID: id) {
                    try? await self.library.removeAttempt(songID: id)
                    if !attempt.isTranscode || attempt.attempts >= 0 {
                        try? FileManager.default.removeItem(
                            at: self.files.downloadsDirectory.appendingPathComponent(attempt.fileName)
                        )
                    }
                }
            }
            self.requestReconcile(allowRetry: true)
        }
    }

    // MARK: - Changes from other models

    /// Applies a song list read from the server to the sources built from it.
    ///
    /// A complete list replaces the source's ids. An incomplete one, such as a
    /// page of an album, only adds ids that are not wanted yet.
    ///
    /// - Parameters:
    ///   - collection: The list the songs came from.
    ///   - songs: The songs in list order.
    ///   - isComplete: Whether the list holds every song of the source.
    package func received(_ collection: SongCollection, songs: [Song], isComplete: Bool) {
        guard !isStopped, !library.isInMemory else { return }
        let matching = sources.filter { $0.key.collection == collection }.map(\.key)
        guard !matching.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            for source in matching {
                do {
                    let rows = try self.library.downloadSources()
                    guard let row = rows.first(where: { $0.key == source.key }) else { continue }
                    let incoming = songs.map(\.id)
                    var ids = row.songIDs
                    if isComplete {
                        ids = incoming
                    } else {
                        let seen = Set(ids)
                        ids.append(contentsOf: incoming.filter { !seen.contains($0) })
                    }
                    if ids != row.songIDs {
                        try await self.library.setDownloadSongs(
                            key: source.key,
                            songIDs: ids,
                            checkedAt: Self.milliseconds(Date())
                        )
                    }
                } catch {
                    return
                }
            }
            self.requestReconcile()
        }
    }

    /// Applies one server event.
    ///
    /// - Parameter event: The event to apply.
    package func apply(_ event: ServerEvent) {
        if case .trackUpgraded(let songID, _, _) = event {
            trackUpgraded(songID: songID)
        }
    }

    /// Marks a downloaded song out of date because the server has a better file.
    ///
    /// The old file stays playable until a new download replaces it.
    ///
    /// - Parameter songID: The song's client id.
    package func trackUpgraded(songID: String) {
        guard !isStopped else { return }
        Task { [weak self] in
            guard let self, !self.isStopped else { return }
            if await self.files.outdated(songID: songID) {
                self.requestReconcile()
            }
        }
    }

    // MARK: - Connection and lifecycle

    /// Called when the event stream connects: recovers finished files and retries waited transfers.
    package func connected() {
        guard !isStopped else { return }
        Task { [weak self] in
            guard let self else { return }
            if self.needsRecovery && !self.hasRecovered {
                await self.recoverDownloads()
            }
            self.requestReconcile(allowRetry: true)
        }
    }

    /// Applies a change of the network path.
    ///
    /// - Parameter path: The new path.
    package func networkChanged(_ path: NetworkPath) {
        guard path != networkPath else { return }
        networkPath = path
        requestReconcile()
    }

    /// Uses a new REST client and restarts every running transfer.
    ///
    /// - Parameter rest: The new client.
    package func update(rest: RestClient) {
        self.rest = rest
        revision += 1
        let newRevision = revision
        guard !isStopped else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.library.setSetting(newRevision, key: Self.revisionKey)
            let running = await self.transfers.running()
            await self.transfers.cancel(songIDs: Set(running.map(\.songID)))
            self.requestReconcile()
        }
    }

    /// Waits until every transfer started or waiting has settled.
    package func waitUntilDrained() async {
        await waitUntilReconciled()
        guard hasActiveWork, !isStopped else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            drainWaiters.append(continuation)
        }
    }

    /// Stops the manager and invalidates the transfer runner, for sign-out.
    package func stop() async {
        guard !isStopped else { return }
        isStopped = true
        eventTask?.cancel()
        eventTask = nil
        stateTask?.cancel()
        stateTask = nil
        let drains = drainWaiters
        drainWaiters = []
        for waiter in drains { waiter.resume() }
        let reconcilers = reconcileWaiters
        reconcileWaiters = []
        for waiter in reconcilers { waiter.resume() }
        await transfers.invalidate()
    }

    /// Runs a reconcile now and waits for it, for tests.
    package func waitUntilReconciled() async {
        if !isReconciling {
            requestReconcile()
        }
        guard isReconciling else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            reconcileWaiters.append(continuation)
        }
    }

    // MARK: - Observation

    /// Applies a stored download snapshot to the observable state.
    private func apply(_ snapshot: DownloadSnapshot) {
        var map: [DownloadSource: [String]] = [:]
        for row in snapshot.sources {
            if let source = row.source {
                map[source] = row.songIDs
            }
        }
        sources = map
        done = snapshot.done
        let wanted = Set(snapshot.sources.flatMap(\.songIDs))
        for id in Array(items.keys) where snapshot.done.contains(id) || !wanted.contains(id) {
            items.removeValue(forKey: id)
        }
    }

    // MARK: - Transfers

    /// Handles one transfer event.
    private func handle(_ event: TransferEvent) async {
        guard !isStopped else { return }
        switch event {
        case .progress(let job, let received, let expected):
            guard job.revision == revision, let item = items[job.songID], case .downloading = item.state else {
                return
            }
            if let expected, expected > 0 {
                item.state = .downloading(fraction: min(1, max(0, Double(received) / Double(expected))))
            }
        case .finished(let job, let status, let byteCount):
            await handleFinished(job, status: status, byteCount: byteCount)
        case .failed(let job, let error):
            await handleFailed(job, error: error)
        case .drained:
            requestReconcile()
        }
    }

    /// Handles a finished transfer with its HTTP status.
    private func handleFinished(_ job: TransferJob, status: Int, byteCount: Int64) async {
        if status == 401 {
            if job.revision == revision {
                onUnauthorized?()
            } else {
                requestReconcile()
            }
            return
        }
        guard job.revision == revision else { return }
        switch status {
        case 200, 206:
            do {
                let dbSources = try library.downloadSources()
                if dbSources.contains(where: { $0.songIDs.contains(job.songID) }) {
                    try await files.finish(songID: job.songID)
                    items.removeValue(forKey: job.songID)
                    if let finished = try? library.keptSong(songID: job.songID) {
                        done.insert(finished.songID)
                    }
                    onFinished?(job.songID)
                } else {
                    // The song stopped being wanted while its file was moving into place.
                    try? FileManager.default.removeItem(
                        at: files.downloadsDirectory.appendingPathComponent(job.fileName)
                    )
                }
            } catch {
                // A failed read or a closed store: reconcile changes nothing and tries again later.
            }
            resumeDrainWaiters()
            requestReconcile()
        case 403:
            await refuseAll()
        case 404:
            await markFailed(job.songID, failure: .notOnServer)
            requestReconcile()
        default:
            await countAttempt(job.songID)
            requestReconcile()
        }
    }

    /// Handles a failed transfer.
    private func handleFailed(_ job: TransferJob, error: HSError) async {
        guard job.revision == revision else { return }
        switch error {
        case .cancelled:
            return
        case .offline:
            items[job.songID] = DownloadItem(state: .waiting(.connection))
        case .unreachable, .untrustedCertificate:
            items[job.songID] = DownloadItem(state: .waiting(.server))
        case .unauthorized:
            onUnauthorized?()
        case .forbidden:
            await refuseAll()
        case .notFound:
            await markFailed(job.songID, failure: .notOnServer)
            requestReconcile()
        default:
            await countAttempt(job.songID)
            requestReconcile()
        }
        resumeDrainWaiters()
    }

    /// Counts one retryable failure, failing the song after three tries.
    private func countAttempt(_ songID: String) async {
        do {
            guard let current = try library.attempt(songID: songID) else { return }
            let attempts = current.attempts + 1
            let updated = DownloadAttempt(
                songID: current.songID,
                fileName: current.fileName,
                file: current.file,
                isTranscode: current.isTranscode,
                attempts: attempts,
                failure: attempts >= 3 ? .serverError : nil
            )
            try await library.saveAttempt(updated)
            if attempts >= 3 {
                items[songID] = DownloadItem(state: .failed(.serverError))
            } else {
                items[songID] = DownloadItem(state: .waiting(.server))
            }
        } catch {
            return
        }
        resumeDrainWaiters()
    }

    /// Marks a song failed and stores the reason with its attempt.
    private func markFailed(_ songID: String, failure: DownloadFailure) async {
        items[songID] = DownloadItem(state: .failed(failure))
        if let attempt = try? library.attempt(songID: songID) {
            let failed = DownloadAttempt(
                songID: attempt.songID,
                fileName: attempt.fileName,
                file: attempt.file,
                isTranscode: attempt.isTranscode,
                attempts: attempt.attempts,
                failure: failure
            )
            try? await library.saveAttempt(failed)
        }
        resumeDrainWaiters()
    }

    /// Stops every transfer after the server refused downloads.
    private func refuseAll() async {
        isRefused = true
        let running = items.filter {
            if case .downloading = $0.value.state { return true }
            return false
        }
        await transfers.cancel(songIDs: Set(running.keys))
        for (id, item) in items {
            switch item.state {
            case .downloading, .fetching, .waiting:
                item.state = .failed(.serverError)
                if let attempt = try? library.attempt(songID: id) {
                    let failed = DownloadAttempt(
                        songID: attempt.songID,
                        fileName: attempt.fileName,
                        file: attempt.file,
                        isTranscode: attempt.isTranscode,
                        attempts: attempt.attempts,
                        failure: .serverError
                    )
                    try? await library.saveAttempt(failed)
                }
            default:
                break
            }
        }
        resumeDrainWaiters()
    }

    /// Cancels the transfers of songs and deletes their rows, attempts and files at once.
    private func removeFilesNow(_ songIDs: [String]) async {
        guard !songIDs.isEmpty else { return }
        await transfers.cancel(songIDs: Set(songIDs))
        for songID in songIDs {
            do {
                try await files.removeDownload(songID: songID)
            } catch {
                // A closed store deletes nothing more.
            }
            items.removeValue(forKey: songID)
            done.remove(songID)
        }
    }

    // MARK: - Reconciliation

    /// Schedules a reconcile pass, joining one already running.
    private func requestReconcile(allowRetry: Bool = false) {
        guard !isStopped, !library.isInMemory else { return }
        pendingAllowRetry = pendingAllowRetry || allowRetry
        if isReconciling {
            reconcileAgain = true
            return
        }
        isReconciling = true
        Task { [weak self] in
            guard let self else { return }
            repeat {
                self.reconcileAgain = false
                let retry = self.pendingAllowRetry
                self.pendingAllowRetry = false
                await self.reconcile(allowRetry: retry)
            } while (self.reconcileAgain || self.pendingAllowRetry) && !self.isStopped
            self.isReconciling = false
            let waiters = self.reconcileWaiters
            self.reconcileWaiters = []
            for waiter in waiters { waiter.resume() }
            self.resumeDrainWaiters()
        }
    }

    /// One pass over every source, finished row, attempt and running transfer.
    ///
    /// A failed read stops the pass and changes nothing.
    private func reconcile(allowRetry: Bool) async {
        guard !isStopped, !library.isInMemory else { return }
        let dbSources: [DownloadSourceRow]
        let doneRows: [KeptSongRow]
        let attempts: [DownloadAttempt]
        do {
            dbSources = try library.downloadSources()
            doneRows = try library.downloads()
            attempts = try library.attempts()
        } catch {
            return
        }
        var map: [DownloadSource: [String]] = [:]
        for row in dbSources {
            if let source = row.source {
                map[source] = row.songIDs
            }
        }
        sources = map
        done = Set(doneRows.map(\.songID))
        var holders: [String: [DownloadSource]] = [:]
        for (source, ids) in map {
            for id in ids {
                holders[id, default: []].append(source)
            }
        }
        let rowsBySong = Dictionary(doneRows.map { ($0.songID, $0) }, uniquingKeysWith: { first, _ in first })
        let attemptsBySong = Dictionary(attempts.map { ($0.songID, $0) }, uniquingKeysWith: { first, _ in first })
        var runningIDs = Set((await transfers.running()).map(\.songID))
        let directory = files.downloadsDirectory
        let fileManager = FileManager.default
        let allowsCellular = library.setting(Bool.self, key: Self.cellularKey) ?? false
        let quality = DownloadQuality(rawValue: library.setting(String.self, key: Self.qualityKey) ?? "") ?? .original

        // Wanted songs: settle what is finished, cancel what runs for nothing, collect what needs a lookup.
        var needLookup: [String] = []
        for songID in holders.keys.sorted() {
            if let item = items[songID], case .failed = item.state, attemptsBySong[songID] == nil {
                continue
            }
            if let existing = rowsBySong[songID] {
                let exists = fileManager.fileExists(atPath: directory.appendingPathComponent(existing.fileName).path)
                if !exists {
                    await files.unreadable(songID: songID)
                } else if !existing.isOutdated {
                    items.removeValue(forKey: songID)
                    continue
                }
            }
            if runningIDs.contains(songID) {
                if items[songID] == nil {
                    items[songID] = DownloadItem(state: .downloading(fraction: nil))
                }
                continue
            }
            if let attempt = attemptsBySong[songID] {
                if let failure = attempt.failure {
                    items[songID] = DownloadItem(state: .failed(failure))
                    continue
                }
                let attemptURL = directory.appendingPathComponent(attempt.fileName)
                let size = Self.fileSize(attemptURL)
                let fileOK = fileManager.fileExists(atPath: attemptURL.path)
                    && (attempt.isTranscode ? size > 0 : size == attempt.file.size)
                if fileOK {
                    do {
                        try await files.finish(songID: songID)
                        items.removeValue(forKey: songID)
                        onFinished?(songID)
                    } catch {
                        // Leave the attempt for the next pass.
                    }
                    continue
                }
                if attempt.attempts >= 3 {
                    items[songID] = DownloadItem(state: .failed(.serverError))
                    continue
                }
                if attempt.attempts > 0 && !allowRetry {
                    items[songID] = DownloadItem(state: .waiting(.server))
                    continue
                }
            }
            if isRefused {
                items[songID] = DownloadItem(state: .failed(.serverError))
                continue
            }
            if !canDownload {
                items[songID] = DownloadItem(state: .failed(.notOnServer))
                continue
            }
            if !networkPath.isSatisfied {
                items[songID] = DownloadItem(state: .waiting(.connection))
                continue
            }
            if networkPath.isExpensive && !allowsCellular {
                items[songID] = DownloadItem(state: .waiting(.wifi))
                continue
            }
            needLookup.append(songID)
        }

        // Songs no longer wanted: cancel their transfers and remove files once nothing else is unfinished.
        let unwanted = Set(rowsBySong.keys)
            .union(attemptsBySong.keys)
            .union(items.keys)
            .subtracting(holders.keys)
        let cancelIDs = unwanted.intersection(runningIDs)
        if !cancelIDs.isEmpty {
            await transfers.cancel(songIDs: cancelIDs)
            runningIDs.subtract(cancelIDs)
        }
        let anyUnfinished = items.values.contains { item in
            switch item.state {
            case .downloading, .fetching, .waiting(nil):
                return true
            default:
                return false
            }
        }
        for songID in unwanted.sorted() {
            if runningIDs.contains(songID) { continue }
            if !anyUnfinished {
                do {
                    try await files.removeDownload(songID: songID)
                } catch {
                    // A closed store deletes nothing more.
                }
                done.remove(songID)
            }
            items.removeValue(forKey: songID)
        }

        // Look up the stored file of songs that need a transfer, batched by source and four at a time.
        if !needLookup.isEmpty {
            var lookups: [String: SongLookup] = [:]
            var missing: Set<String> = []
            var reachedServer = true
            let needed = Set(needLookup)
            for (source, ids) in map where source != .songs {
                if !ids.contains(where: { needed.contains($0) && lookups[$0] == nil && !missing.contains($0) }) {
                    continue
                }
                do {
                    for lookup in try await rest.files(in: source) where needed.contains(lookup.song.id) {
                        if lookup.file != nil {
                            lookups[lookup.song.id] = lookup
                        } else {
                            missing.insert(lookup.song.id)
                        }
                    }
                } catch let error as HSError {
                    if error == .unauthorized { onUnauthorized?() }
                    if Self.isUnreachable(error) {
                        reachedServer = false
                    }
                } catch {
                    reachedServer = false
                }
            }
            let remaining = needLookup.filter { lookups[$0] == nil && !missing.contains($0) }
            var index = 0
            while index < remaining.count {
                let chunk = Array(remaining[index..<min(index + 4, remaining.count)])
                index += chunk.count
                await withTaskGroup(of: (String, SongLookup??, HSError?).self) { group in
                    for id in chunk {
                        let rest = self.rest
                        group.addTask {
                            do {
                                return (id, .some(try await rest.song(id: id)), nil)
                            } catch let error as HSError {
                                return (id, .none, error)
                            } catch {
                                return (id, .none, .unreachable)
                            }
                        }
                    }
                    for await (id, value, error) in group {
                        switch value {
                        case .some(.some(let lookup)):
                            if lookup.file != nil {
                                lookups[id] = lookup
                            } else {
                                missing.insert(id)
                            }
                        case .some(.none):
                            missing.insert(id)
                        default:
                            if let error {
                                if error == .unauthorized { onUnauthorized?() }
                                if Self.isUnreachable(error) {
                                    reachedServer = false
                                }
                            }
                        }
                    }
                }
            }
            for id in needLookup {
                if let item = items[id], case .failed = item.state { continue }
                if let lookup = lookups[id], let file = lookup.file {
                    await startTransfer(
                        songID: id,
                        file: file,
                        quality: quality,
                        existingAttempts: attemptsBySong[id]?.attempts ?? 0
                    )
                } else if missing.contains(id) {
                    items[id] = DownloadItem(state: .failed(.notOnServer))
                } else if !reachedServer {
                    items[id] = DownloadItem(state: .waiting(networkPath.isSatisfied ? .server : .connection))
                }
            }
        }
        resumeDrainWaiters()
    }

    /// Saves the attempt and hands one transfer to the runner.
    private func startTransfer(
        songID: String,
        file: StoredFile,
        quality: DownloadQuality,
        existingAttempts: Int
    ) async {
        let delivery = FormatPolicy.downloadDelivery(for: file, quality: quality)
        let isTranscode = delivery == .transcode
        guard let fileName = downloadFileName(songID: songID, file: file, isTranscode: isTranscode) else {
            items[songID] = DownloadItem(state: .failed(.notOnServer))
            return
        }
        let attempt = DownloadAttempt(
            songID: songID,
            fileName: fileName,
            file: file,
            isTranscode: isTranscode,
            attempts: existingAttempts,
            failure: nil
        )
        do {
            if try await files.adoptKept(songID: songID, as: attempt) {
                items.removeValue(forKey: songID)
                done.insert(songID)
                onFinished?(songID)
                return
            }
            try await library.saveAttempt(attempt)
        } catch {
            return
        }
        let expected: Int64? = isTranscode ? nil : file.size
        let request = isTranscode
            ? rest.transcodeDownloadRequest(id: songID, limitsToStereo: FormatPolicy.limitsToStereo(channels: file.channels))
            : rest.downloadRequest(id: songID)
        let job = TransferJob(
            songID: songID,
            fileName: fileName,
            expectedBytes: expected,
            revision: revision
        )
        items[songID] = DownloadItem(state: .downloading(fraction: nil))
        transfers.start(request, job: job)
    }

    /// Looks up every file in the downloads folder after the library database was replaced.
    private func recoverDownloads() async {
        hasRecovered = true
        needsRecovery = false
        let directory = files.downloadsDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names {
            let url = directory.appendingPathComponent(name)
            guard let parsed = Self.parseDownloadName(name) else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            do {
                let lookup = try await rest.song(id: parsed.songID)
                guard let lookup, let file = lookup.file else {
                    try? FileManager.default.removeItem(at: url)
                    continue
                }
                let size = Self.fileSize(url)
                let matches: Bool
                if parsed.isTranscode {
                    matches = size > 0
                } else {
                    matches = size == file.size && file.suffix == parsed.suffix
                }
                if matches {
                    let attempt = DownloadAttempt(
                        songID: parsed.songID,
                        fileName: name,
                        file: file,
                        isTranscode: parsed.isTranscode
                    )
                    try await library.saveAttempt(attempt)
                    try await library.addDownloadSong(key: DownloadSource.songs.key, song: lookup.song)
                    try await files.finish(songID: parsed.songID)
                } else {
                    try? FileManager.default.removeItem(at: url)
                }
            } catch let error as HSError {
                if error == .unauthorized { onUnauthorized?() }
                if Self.isUnreachable(error) || error == .unauthorized {
                    hasRecovered = false
                    needsRecovery = true
                    return
                }
                try? FileManager.default.removeItem(at: url)
            } catch {
                try? FileManager.default.removeItem(at: url)
            }
        }
        if hasRecovered {
            await library.setSetting(false, key: Self.recoveryKey)
        }
        resumeDrainWaiters()
    }

    /// A parsed download file name.
    private struct ParsedDownloadName {
        let songID: String
        let suffix: String
        let isTranscode: Bool
    }

    /// Parses `<songID>-<size>.<suffix>` and `<songID>-<size>.t.opus` back to the song id.
    private static func parseDownloadName(_ name: String) -> ParsedDownloadName? {
        var stem = name
        var suffix: String
        var isTranscode = false
        if name.hasSuffix(".t.opus") {
            isTranscode = true
            stem = String(name.dropLast(".t.opus".count))
            suffix = "opus"
        } else if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            stem = String(name[..<dot])
            suffix = String(name[name.index(after: dot)...])
        } else {
            return nil
        }
        guard let dash = stem.lastIndex(of: "-") else { return nil }
        let sizeText = stem[stem.index(after: dash)...]
        guard !sizeText.isEmpty, sizeText.allSatisfy(\.isNumber) else { return nil }
        let songID = String(stem[..<dash])
        guard !songID.isEmpty else { return nil }
        return ParsedDownloadName(songID: songID, suffix: suffix, isTranscode: isTranscode)
    }

    // MARK: - Helpers

    /// Whether any song is still waiting to start or transferring.
    private var hasActiveWork: Bool {
        items.values.contains { item in
            switch item.state {
            case .downloading, .fetching:
                return true
            case .waiting(let wait):
                return wait == nil
            case .failed:
                return false
            }
        }
    }

    /// Resumes everyone waiting for the transfers to drain when none is active.
    private func resumeDrainWaiters() {
        guard !hasActiveWork else { return }
        let waiters = drainWaiters
        drainWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Whether an error means the server could not be reached.
    private static func isUnreachable(_ error: HSError) -> Bool {
        switch error {
        case .offline, .unreachable, .untrustedCertificate:
            return true
        default:
            return false
        }
    }

    /// The size of a file in bytes.
    private static func fileSize(_ url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber
        else { return 0 }
        return size.int64Value
    }

    /// Converts a date to unix milliseconds.
    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}

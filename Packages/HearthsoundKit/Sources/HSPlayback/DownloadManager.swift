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
    /// How many of the failed songs are not on the server.
    package let notOnServer: Int
    /// Why the unfinished songs wait, when they wait.
    package let wait: DownloadWait?
    /// The share of the whole source that is downloaded, counting finished songs as complete,
    /// when any transfer runs.

    package let fraction: Double?

    /// Creates a summary.
    package init(
        total: Int = 0,
        done: Int = 0,
        failed: Int = 0,
        notOnServer: Int = 0,
        wait: DownloadWait? = nil,
        fraction: Double? = nil
    ) {
        self.total = total
        self.done = done
        self.failed = failed
        self.notOnServer = notOnServer
        self.wait = wait
        self.fraction = fraction
    }

    /// Whether everything the source wants is downloaded, including an empty source.
    package var isComplete: Bool {
        done == total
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
    /// How long a used-up daily fetch quota waits before it is tried again, in milliseconds.
    private static let quotaWait: Int64 = 24 * 60 * 60 * 1000
    /// The space downloads may use until the listener changes it.
    package nonisolated static let defaultLimit: Int64 = 10_000_000_000
    /// How much free space the phone must keep beyond the downloads, in bytes.
    package nonisolated static let minimumFreeBytes: Int64 = 500_000_000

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
    /// Called with the songs whose download files were removed, for their saved covers and lyrics.
    package var onRemoved: (([String]) -> Void)?
    /// Reads one list from the server, for the album refresh on connecting.
    package var readList: (@Sendable (SongCollection) async -> HSError?)?
    /// Whether the account may download.
    package var canDownload: Bool
    /// Whether the account may ask the server to fetch songs.
    package var canAcquire: Bool

    private let library: LibraryStore
    private let files: SongFiles
    private let transfers: any DownloadTransferring
    private var rest: RestClient
    private let clock: any HSTiming
    private let availableBytes: @Sendable () -> Int64
    private var revision: Int
    private var networkPath = NetworkPath(isSatisfied: true, isExpensive: false)
    private var isStopped = false
    private var isPaused = false
    private var isReconciling = false
    private var reconcileAgain = false
    private var pendingAllowRetry = false
    private var needsRecovery = false
    private var hasRecovered = false
    private var isRecovering = false
    private var recoveryAgain = false
    private var isRefreshingSources = false
    private var isCheckingFetches = false
    private var acquireRequests: [String: Int] = [:]
    private var appliedCellular: Bool
    private var blockedFiles: [String: StoredFile] = [:]
    private var retriedIDs: Set<String> = []
    private var sourceWriteTail: Task<Void, Never>?
    private var sawDrained = false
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
    ///   - availableBytes: Reads the free space on the downloads volume for the space check.
    package init(
        library: LibraryStore,
        files: SongFiles,
        transfers: any DownloadTransferring,
        rest: RestClient,
        clock: any HSTiming = SystemTiming(),
        canDownload: Bool,
        canAcquire: Bool,
        availableBytes: @escaping @Sendable () -> Int64 = { Int64.max }
    ) {
        self.library = library
        self.files = files
        self.transfers = transfers
        self.rest = rest
        self.clock = clock
        self.availableBytes = availableBytes
        self.appliedCellular = library.setting(Bool.self, key: Self.cellularKey) ?? false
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
        var notOnServer = 0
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
            case .failed(let failure):
                failed += 1
                if failure == .notOnServer { notOnServer += 1 }
            }
        }
        let whole = fractions.isEmpty ? nil : (Double(doneCount) + fractions.reduce(0, +)) / Double(ids.count)
        return DownloadSummary(
            total: ids.count,
            done: doneCount,
            failed: failed,
            notOnServer: notOnServer,
            wait: wait,
            fraction: whole
        )
    }

    /// Whether a background refresh has work it can change: a playlist or Liked Songs source exists,
    /// or a song waits for the server to fetch it.
    package var needsBackgroundRefresh: Bool {
        if sources.keys.contains(where: { source in
            switch source {
            case .playlist, .liked:
                return true
            default:
                return false
            }
        }) {
            return true
        }
        return items.values.contains { item in
            if case .fetching = item.state { return true }
            return false
        }
    }

    /// How many wanted songs are still waiting or downloading.
    package var unfinishedCount: Int {
        items.values.filter { item in
            switch item.state {
            case .downloading, .fetching, .waiting:
                return true
            case .failed:
                return false
            }
        }.count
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

    /// Re-applies the download settings: waiting songs are checked again and transfers follow a
    /// changed network rule.
    package func settingsChanged() {
        guard !isStopped else { return }
        let allowsCellular = library.setting(Bool.self, key: Self.cellularKey) ?? false
        if allowsCellular != appliedCellular {
            appliedCellular = allowsCellular
            // Running transfers carry the old network permission on their requests: restart them.
            Task { [weak self] in
                guard let self else { return }
                let running = await self.transfers.running()
                guard !running.isEmpty else { return }
                await self.transfers.cancel(songIDs: Set(running.map(\.songID)))
            }
        }
        requestReconcile()
    }

    /// Removes every download source, file, saved cover and stored lyrics page.
    package func removeAll() async {
        guard !isStopped, !library.isInMemory else { return }
        let songIDs = Array(Set(sources.values.flatMap { $0 }))
        do {
            try await library.removeAllDownloadSources()
        } catch {
            return
        }
        await removeFilesNow(songIDs)
        requestReconcile()
    }

    /// Tries again every song of a list that failed or waited for the quota.
    ///
    /// - Parameter source: The list to retry.
    package func retry(_ source: DownloadSource) {
        retry(ids: sources[source] ?? [])
    }

    /// Tries again one song that failed or waited for the quota.
    ///
    /// - Parameter songID: The song's client id.
    package func retry(songID: String) {
        retry(ids: [songID])
    }

    /// Retries the failed songs among the given ids, leaving running and waiting ones alone.
    private func retry(ids: [String]) {
        guard !isStopped else { return }
        Task { [weak self] in
            guard let self else { return }
            var didRetry = false
            for id in ids {
                guard let item = self.items[id] else { continue }
                let retryable: Bool
                switch item.state {
                case .failed, .waiting(.quota):
                    retryable = true
                default:
                    retryable = false
                }
                guard retryable else { continue }
                didRetry = true
                self.items.removeValue(forKey: id)
                self.acquireRequests.removeValue(forKey: id)
                self.retriedIDs.insert(id)
                if let attempt = try? self.library.attempt(songID: id) {
                    try? await self.library.removeAttempt(songID: id)
                    try? FileManager.default.removeItem(
                        at: self.files.downloadsDirectory.appendingPathComponent(attempt.fileName)
                    )
                }
            }
            guard didRetry else { return }
            self.isRefused = false
            await self.library.setSetting(0, key: Self.quotaKey)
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
        blockedFiles.removeAll()
        let previous = sourceWriteTail
        sourceWriteTail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            for source in matching {
                let rows: [DownloadSourceRow]
                do {
                    rows = try self.library.downloadSources()
                } catch {
                    return
                }
                guard let row = rows.first(where: { $0.key == source.key }) else { continue }
                let incoming = songs.map(\.id)
                var ids = row.songIDs
                if isComplete {
                    ids = incoming
                } else {
                    let seen = Set(ids)
                    ids.append(contentsOf: incoming.filter { !seen.contains($0) })
                }
                do {
                    // A source removed while this read ran stays removed; the store only updates one that exists.
                    let updated = try await self.library.setDownloadSongs(
                        key: source.key,
                        songIDs: ids,
                        checkedAt: Self.milliseconds(Date())
                    )
                    if !updated { continue }
                } catch {
                    return
                }
            }
            self.requestReconcile()
        }
    }

    /// Checks the playlist sources against a newly read playlist list.
    ///
    /// A source whose playlist is no longer in the list is read once more; only a playlist the
    /// server says does not exist any more is removed.
    ///
    /// - Parameter playlists: The stored playlist list.
    package func playlistsRead(_ playlists: [Playlist]) {
        guard !isStopped, !library.isInMemory else { return }
        let ids = Set(playlists.map(\.id))
        let missingSources = sources.keys.filter { source in
            if case .playlist(let id) = source { return !ids.contains(id) }
            return false
        }
        guard !missingSources.isEmpty else { return }
        blockedFiles.removeAll()
        let previous = sourceWriteTail
        sourceWriteTail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            var removed = false
            for source in missingSources {
                do {
                    _ = try await self.rest.files(in: source)
                } catch let error as HSError where error == .notFound {
                    try? await self.library.removeDownloadSource(key: source.key)
                    removed = true
                } catch {
                    // The server could not answer; keep the source and try again later.
                }
                guard !self.isStopped else { return }
            }
            if removed {
                self.requestReconcile()
            }
        }
    }

    /// Applies one server event.
    ///
    /// - Parameter event: The event to apply.
    package func apply(_ event: ServerEvent) {
        switch event {
        case .trackUpgraded(let songID, _, _):
            trackUpgraded(songID: songID)
        case .acquisitionUpdated(let updated):
            acquisitionUpdated(updated)
        case .trackAvailability(let songID, let availability):
            guard !isStopped, isWanted(songID), !done.contains(songID) else { return }
            if availability.isStored {
                storedEvent(songID)
            } else if let item = items[songID], case .fetching = item.state {
                // The song may have lost its acquisition; check it with the server.
                Task { [weak self] in
                    await self?.resyncFetches()
                }
            }
        default:
            break
        }
    }

    /// Applies a stored availability event to a wanted song.
    ///
    /// A song being fetched moves on to its lookup; a waiting or failed fetch is looked up again.
    ///
    /// - Parameter songID: The song's client id.
    private func storedEvent(_ songID: String) {
        guard let item = items[songID] else {
            requestReconcile()
            return
        }
        switch item.state {
        case .fetching(let percent):
            if percent != 100 {
                item.state = .fetching(percent: 100)
            }
            requestReconcile()
        case .downloading:
            break
        case .waiting, .failed:
            items[songID] = DownloadItem(state: .waiting(.server))
            requestReconcile()
        }
    }

    /// Updates a song being fetched without lowering it once it reached 100 percent and waits for its lookup.
    ///
    /// - Parameters:
    ///   - item: The song's item.
    ///   - percent: The progress the server reported.
    private func markFetching(_ item: DownloadItem, percent: Int?) {
        if case .fetching(100) = item.state, percent != 100 { return }
        if case .fetching(let current) = item.state, current == 100, percent == 100 { return }
        item.state = .fetching(percent: percent)
    }

    /// Applies a live acquisition update to the song it targets, when that song is being downloaded.
    ///
    /// - Parameter updated: The acquisition the server reported.
    private func acquisitionUpdated(_ updated: Acquisition) {
        let songID = updated.targetID
        guard !isStopped, isWanted(songID), !done.contains(songID),
              let item = items[songID], case .fetching = item.state
        else { return }
        if updated.state == .completed {
            item.state = .fetching(percent: 100)
            acquireRequests.removeValue(forKey: songID)
            requestReconcile()
            return
        }
        if updated.state == .failed || updated.state == .cancelled {
            item.state = .failed(Self.fetchFailure(from: updated))
            acquireRequests.removeValue(forKey: songID)
            return
        }
        markFetching(item, percent: updated.percent)
    }

    /// The failure of an acquisition row or update that failed or was cancelled.
    ///
    /// - Parameter acquisition: The row.
    /// - Returns: The download failure to show.
    private static func fetchFailure(from acquisition: Acquisition) -> DownloadFailure {
        if let reason = acquisition.failureReason?.rawValue, !reason.isEmpty {
            return .fetchFailed(reason)
        }
        if acquisition.state == .cancelled {
            return .fetchFailed(FailureReason.cancelled.rawValue)
        }
        return .serverError
    }

    /// Marks a downloaded song out of date because the server has a better file.
    ///
    /// The old file stays playable until a new download replaces it.
    ///
    /// - Parameter songID: The song's client id.
    package func trackUpgraded(songID: String) {
        guard !isStopped else { return }
        blockedFiles.removeValue(forKey: songID)
        Task { [weak self] in
            guard let self, !self.isStopped else { return }
            if await self.files.outdated(songID: songID) {
                self.requestReconcile()
            }
        }
    }

    // MARK: - Connection and lifecycle

    /// Called when the event stream connects: retries waited transfers, recovers finished files,
    /// refreshes old album sources and checks the stored files of single songs, then reconciles again.
    package func connected() {
        guard !isStopped else { return }
        blockedFiles.removeAll()
        Task { [weak self] in
            guard let self else { return }
            self.requestReconcile(allowRetry: true)
            if self.needsRecovery && !self.hasRecovered {
                await self.recoverOnce()
            }
            await self.refreshStaleSources()
            await self.resyncFetches()
            if !self.isStopped {
                self.requestReconcile(allowRetry: true)
            }
        }
    }

    /// Re-checks the songs being fetched and hands over whatever can be transferred now, for a
    /// background refresh.
    package func refreshNow() async {
        guard !isStopped else { return }
        await sourceWriteTail?.value
        await resyncFetches()
        requestReconcile(allowRetry: true)
        await waitUntilReconciled()
    }

    /// Re-checks the songs being fetched after the event stream lost its place, then reconciles.
    package func resync() {
        guard !isStopped else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.resyncFetches()
            if !self.isStopped {
                self.requestReconcile()
            }
        }
    }

    /// Checks the songs being fetched with the server.
    ///
    /// A stored song moves on to its transfer. A song with an active acquisition keeps its
    /// progress; one with no acquisition is requested once more, then fails with no source. While
    /// the daily quota is used up no request is sent and a song without an acquisition waits for it.
    private func resyncFetches() async {
        guard !isCheckingFetches else { return }
        isCheckingFetches = true
        defer { isCheckingFetches = false }
        guard canAcquire, AcquisitionService.isAvailable, !isStopped else { return }
        let ids = items.keys.filter { id in
            if let item = items[id], case .fetching = item.state { return true }
            return false
        }.sorted()
        guard !ids.isEmpty else { return }
        let quotaAt = library.setting(Int64.self, key: Self.quotaKey) ?? 0
        let quotaBlocked = quotaAt > Self.milliseconds(Date())
        var index = 0
        while index < ids.count && !isStopped {
            let chunk = Array(ids[index..<min(index + 100, ids.count)])
            index += chunk.count
            let entries: [AvailabilityEntry]
            do {
                entries = try await rest.availability(ids: chunk)
            } catch let error as HSError {
                if error == .unauthorized { onUnauthorized?() }
                return
            } catch {
                return
            }
            guard !isStopped else { return }
            let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var again: [String] = []
            var stored = false
            for id in chunk {
                guard let item = items[id], case .fetching(let percent) = item.state else { continue }
                guard let entry = byID[id] else {
                    if quotaBlocked {
                        item.state = .waiting(.quota)
                    } else if (acquireRequests[id] ?? 0) < 2 {
                        again.append(id)
                    } else {
                        item.state = .failed(.fetchFailed(FailureReason.noCandidates.rawValue))
                        acquireRequests.removeValue(forKey: id)
                    }
                    continue
                }
                if entry.state.isStored {
                    if percent != 100 { item.state = .fetching(percent: 100) }
                    stored = true
                    continue
                }
                // An active acquisition, or a running fetch that has not named one yet.
                if entry.state == .acquiring || entry.acquisitionID?.isEmpty == false {
                    markFetching(item, percent: entry.percent ?? percent)
                    continue
                }
                if quotaBlocked {
                    item.state = .waiting(.quota)
                } else if (acquireRequests[id] ?? 0) < 2 {
                    again.append(id)
                } else {
                    item.state = .failed(.fetchFailed(FailureReason.noCandidates.rawValue))
                    acquireRequests.removeValue(forKey: id)
                }
            }
            if stored { requestReconcile() }
            if !again.isEmpty, !quotaBlocked { await requestAcquisitions(ids: again) }
        }
    }

    /// Asks the server to fetch songs that have no stored file, in batches of fifty.
    ///
    /// Songs a user retried are sent in their own batch with the cooldown ignored. Each batch is
    /// filtered to the songs still wanted before it is sent. A used-up quota marks the refused
    /// songs as waiting and records when to try again; any other refusal fails them with its reason.
    ///
    /// - Parameter ids: The songs to request, in order.
    private func requestAcquisitions(ids: [String]) async {
        guard canAcquire, AcquisitionService.isAvailable, !isStopped, !isPaused, !ids.isEmpty else { return }
        var pending = ids
        while !isStopped, !isPaused {
            let wanted = pending.filter { isWanted($0) && !done.contains($0) }
            guard !wanted.isEmpty else { return }
            let retried = wanted.filter { retriedIDs.contains($0) }
            let useRetry = !retried.isEmpty
            let pool = useRetry ? retried : wanted
            let chunk = Array(pool.prefix(50))
            let chunkSet = Set(chunk)
            pending.removeAll { chunkSet.contains($0) }
            if useRetry {
                retriedIDs.subtract(chunk)
            }
            for id in chunk {
                if let item = items[id], case .fetching = item.state { continue }
                items[id] = DownloadItem(state: .fetching(percent: nil))
            }
            let rows: [Acquisition]
            do {
                rows = try await rest.acquire(ids: chunk, priority: .background, retry: useRetry)
            } catch let error as HSError {
                switch error {
                case .unauthorized:
                    onUnauthorized?()
                    return
                case .notFound:
                    // One id the server does not know fails the whole request: ask for each on its own.
                    if chunk.count > 1 {
                        for id in chunk where isWanted(id) && !done.contains(id) {
                            await requestAcquisitions(ids: [id])
                        }
                    } else if let id = chunk.first, isWanted(id), !done.contains(id) {
                        items[id] = DownloadItem(state: .failed(.notOnServer))
                    }
                    continue
                case .forbidden(let reason):
                    await refuseAcquire(reason: reason, chunk: chunk, remaining: pending)
                    return
                default:
                    let waiting: DownloadWait = error == .offline ? .connection : .server
                    for id in chunk where isWanted(id) && !done.contains(id) {
                        if let item = items[id], case .fetching = item.state {
                            item.state = .waiting(waiting)
                        }
                    }
                    return
                }
            } catch {
                for id in chunk where isWanted(id) && !done.contains(id) {
                    if let item = items[id], case .fetching = item.state {
                        item.state = .waiting(.server)
                    }
                }
                return
            }
            guard !isStopped, !isPaused else { return }
            for id in chunk {
                acquireRequests[id, default: 0] += 1
            }
            let byID = Dictionary(rows.map { ($0.targetID, $0) }, uniquingKeysWith: { first, _ in first })
            for id in chunk where isWanted(id) && !done.contains(id) {
                guard let item = items[id], case .fetching = item.state, let row = byID[id] else { continue }
                applyAcquisition(row, to: id, item: item)
            }
        }
    }

    /// Applies one row of an acquire answer to a song being fetched.
    ///
    /// - Parameters:
    ///   - row: The acquisition row.
    ///   - songID: The song's client id.
    ///   - item: The song's item.
    private func applyAcquisition(_ row: Acquisition, to songID: String, item: DownloadItem) {
        if row.state == .completed {
            item.state = .fetching(percent: 100)
            acquireRequests.removeValue(forKey: songID)
            requestReconcile()
            return
        }
        if row.state == .failed || row.state == .cancelled {
            item.state = .failed(Self.fetchFailure(from: row))
            acquireRequests.removeValue(forKey: songID)
            return
        }
        markFetching(item, percent: row.percent)
    }

    /// Applies the server's refusal of an acquire request to the songs that were being requested.
    ///
    /// - Parameters:
    ///   - reason: The stored refusal reason, when the server named one.
    ///   - chunk: The batch the server refused.
    ///   - remaining: The songs of the requests after that batch.
    private func refuseAcquire(reason: String?, chunk: [String], remaining: [String]) async {
        if reason == FailureReason.quotaExceeded.rawValue {
            let until = Self.milliseconds(Date()) + Self.quotaWait
            await library.setSetting(until, key: Self.quotaKey)
            for id in remaining where isWanted(id) && !done.contains(id) {
                items[id] = DownloadItem(state: .waiting(.quota))
            }
            // The server may have admitted the ids before the refused one: check the batch again.
            await resyncFetches()
            return
        }
        let raw = reason.flatMap { $0.isEmpty ? nil : $0 } ?? FailureReason.permissionDenied.rawValue
        for id in chunk + remaining where isWanted(id) && !done.contains(id) {
            items[id] = DownloadItem(state: .failed(.fetchFailed(raw)))
            acquireRequests.removeValue(forKey: id)
        }
    }

    /// Re-reads album sources that were not checked for a day, then checks the stored file of each
    /// song downloaded on its own, all four at a time.
    ///
    /// Only one check runs at a time, and an unreachable server stops it at once.
    private func refreshStaleSources() async {
        guard !isRefreshingSources else { return }
        isRefreshingSources = true
        defer { isRefreshingSources = false }
        let rows: [DownloadSourceRow]
        do {
            rows = try library.downloadSources()
        } catch {
            return
        }
        let nowMs = Self.milliseconds(Date())
        let dayMs: Int64 = 24 * 60 * 60 * 1000
        let staleAlbums: [String] = rows.compactMap { row in
            guard case .album(let id)? = row.source else { return nil }
            if let checked = row.checkedAt, nowMs - checked < dayMs { return nil }
            return id
        }
        if let readList, !staleAlbums.isEmpty {
            let read = readList
            var index = 0
            while index < staleAlbums.count, !isStopped, !isPaused {
                let chunk = Array(staleAlbums[index..<min(index + 4, staleAlbums.count)])
                index += chunk.count
                let unreachable = await withTaskGroup(of: HSError?.self, returning: Bool.self) { group in
                    for id in chunk {
                        group.addTask { await read(.album(id)) }
                    }
                    var stop = false
                    for await error in group {
                        if let error, Self.isUnreachable(error) {
                            stop = true
                            group.cancelAll()
                        }
                    }
                    return stop
                }
                if unreachable { return }
            }
        }
        guard !isStopped, !isPaused,
              let songsRow = rows.first(where: { $0.key == DownloadSource.songs.key }),
              !songsRow.songIDs.isEmpty
        else { return }
        var lookups: [String: StoredFile] = [:]
        var index = 0
        while index < songsRow.songIDs.count, !isStopped, !isPaused {
            let chunk = Array(songsRow.songIDs[index..<min(index + 4, songsRow.songIDs.count)])
            index += chunk.count
            let unreachable = await withTaskGroup(of: (String, SongLookup??, HSError?).self, returning: Bool.self) { group in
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
                var stop = false
                for await (id, value, error) in group {
                    if let error, Self.isUnreachable(error) {
                        stop = true
                        group.cancelAll()
                        continue
                    }
                    if case .some(.some(let lookup)) = value, let file = lookup.file {
                        lookups[id] = file
                    }
                }
                return stop
            }
            if unreachable { return }
        }
        for id in songsRow.songIDs {
            guard !isStopped, !isPaused else { return }
            guard let file = lookups[id] else { continue }
            await applyStoredFile(file, to: id)
        }
    }

    /// Applies the server's stored file to a song downloaded on its own.
    ///
    /// A running or waiting attempt for a different file is cancelled and dropped so the new file
    /// starts fresh. A finished download of a different file is marked out of date, unless an attempt
    /// for the server's file is already in place.
    ///
    /// - Parameters:
    ///   - file: The server's current stored file.
    ///   - songID: The song's client id.
    private func applyStoredFile(_ file: StoredFile, to songID: String) async {
        if let attempt = try? library.attempt(songID: songID), attempt.failure == nil {
            let matches = attempt.file.size == file.size && attempt.file.suffix == file.suffix
            guard !matches else { return }
            await transfers.cancel(songIDs: [songID])
            guard !isStopped else { return }
            try? await library.removeAttempt(songID: songID)
            try? FileManager.default.removeItem(
                at: files.downloadsDirectory.appendingPathComponent(attempt.fileName)
            )
            return
        }
        guard let row = try? library.keptSong(songID: songID), row.isDownload,
              row.file.size != file.size || row.file.suffix != file.suffix
        else { return }
        await files.outdated(songID: songID)
    }

    /// Starts only what a background launch needs: recovers finished files, without starting new downloads.
    package func launch() {
        guard !isStopped else { return }
        Task { [weak self] in
            guard let self else { return }
            if self.needsRecovery && !self.hasRecovered {
                await self.recoverOnce()
            }
            self.requestReconcile()
        }
    }

    /// Runs the recovery once, leaving it for the next connect when the server cannot be reached.
    ///
    /// A connect during a recovery that fails runs it again, so a recovery asked for while another
    /// pass runs is never lost.
    private func recoverOnce() async {
        guard !isRecovering else {
            recoveryAgain = true
            return
        }
        isRecovering = true
        await recoverDownloads()
        isRecovering = false
        if recoveryAgain {
            recoveryAgain = false
            if needsRecovery && !hasRecovered && !isStopped {
                await recoverOnce()
            }
        }
        if !isStopped, hasRecovered {
            requestReconcile()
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

    /// Waits until the transfer runner reports it has drained, or until no transfer is active any more,
    /// and the reconcile that follows it has finished.
    package func waitUntilDrained() async {
        if !sawDrained && hasActiveWork && !isStopped {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if sawDrained || !hasActiveWork || isStopped {
                        continuation.resume()
                    } else {
                        drainWaiters.append(continuation)
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeDrainWaiters(force: true)
                }
            }
        }
        await waitUntilReconciled()
    }

    /// Cancels the running transfers and starts no transfer, lookup or fetch until `resume()`.
    ///
    /// Called while the account's key changes: many transfers and lookups would go out at once, and
    /// each would be refused within milliseconds with the old key.
    package func pause() async {
        guard !isPaused else { return }
        isPaused = true
        let running = Set((await transfers.running()).map(\.songID))
        guard !running.isEmpty else { return }
        await transfers.cancel(songIDs: running)
    }

    /// Lets the downloads go on after `pause()`.
    package func resume() {
        guard isPaused, !isStopped else { return }
        isPaused = false
        requestReconcile()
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
        resumeReconcileWaiters()
        await transfers.invalidate()
    }

    /// Runs a reconcile now and waits for it, or returns early when the task is cancelled.
    package func waitUntilReconciled() async {
        if !isReconciling {
            requestReconcile()
        }
        guard isReconciling else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if !isReconciling || isStopped {
                    continuation.resume()
                } else {
                    reconcileWaiters.append(continuation)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeReconcileWaiters()
            }
        }
    }

    /// Resumes everyone waiting for the reconcile pass, as on sign-out or task cancellation.
    private func resumeReconcileWaiters() {
        let waiters = reconcileWaiters
        reconcileWaiters = []
        for waiter in waiters { waiter.resume() }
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
        for id in Array(items.keys) where !wanted.contains(id) {
            items.removeValue(forKey: id)
            acquireRequests.removeValue(forKey: id)
            retriedIDs.remove(id)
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
            sawDrained = true
            resumeDrainWaiters(force: true)
            requestReconcile()
        }
    }

    /// Handles a finished transfer with its HTTP status.
    private func handleFinished(_ job: TransferJob, status: Int, byteCount: Int64) async {
        if status == 401 {
            guard job.revision == revision else {
                requestReconcile()
                return
            }
            if items[job.songID] != nil {
                items[job.songID] = DownloadItem(state: .waiting(.server))
            }
            onUnauthorized?()
            return
        }
        guard job.revision == revision else {
            requestReconcile()
            return
        }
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
        guard job.revision == revision else {
            requestReconcile()
            return
        }
        switch error {
        case .cancelled:
            if items[job.songID] != nil {
                items[job.songID] = DownloadItem(state: .waiting(.server))
            }
            requestReconcile()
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
        for songID in songIDs {
            blockedFiles.removeValue(forKey: songID)
        }
        await transfers.cancel(songIDs: Set(songIDs))
        for songID in songIDs {
            do {
                try await files.removeDownload(songID: songID)
            } catch {
                // A closed store deletes nothing more.
            }
            items.removeValue(forKey: songID)
            acquireRequests.removeValue(forKey: songID)
            retriedIDs.remove(songID)
            done.remove(songID)
        }
        if !isStopped {
            onRemoved?(songIDs)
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
            self.resumeReconcileWaiters()
            self.resumeDrainWaiters()
        }
    }

    /// One pass over every source, finished row, attempt and running transfer.
    ///
    /// A failed read stops the pass and changes nothing. Signing out during a pass stops it before it
    /// touches the store or the transfers again.
    private func reconcile(allowRetry: Bool) async {
        guard !isStopped, !isPaused, !library.isInMemory, !isRecovering else { return }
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
        guard !isStopped else { return }
        var map: [DownloadSource: [String]] = [:]
        for row in dbSources {
            if let source = row.source {
                map[source] = row.songIDs
            }
        }
        sources = map
        done = Set(doneRows.filter { !$0.isOutdated }.map(\.songID))
        var holders: [String: [DownloadSource]] = [:]
        for (source, ids) in map {
            for id in ids {
                holders[id, default: []].append(source)
            }
        }
        let rowsBySong = Dictionary(doneRows.map { ($0.songID, $0) }, uniquingKeysWith: { first, _ in first })
        let attemptsBySong = Dictionary(attempts.map { ($0.songID, $0) }, uniquingKeysWith: { first, _ in first })
        var runningIDs = Set((await transfers.running()).map(\.songID))
        guard !isStopped else { return }
        let directory = files.downloadsDirectory
        let fileManager = FileManager.default
        let allowsCellular = library.setting(Bool.self, key: Self.cellularKey) ?? false
        let quality = DownloadQuality(rawValue: library.setting(String.self, key: Self.qualityKey) ?? "") ?? .original
        let blockedWait = pathWait(allowsCellular: allowsCellular)
        let quotaAt = library.setting(Int64.self, key: Self.quotaKey) ?? 0
        let quotaBlocked = quotaAt > Self.milliseconds(Date())
        let fetchesAllowed = canAcquire && AcquisitionService.isAvailable
        let limit = library.setting(Int64.self, key: Self.limitKey) ?? Self.defaultLimit

        // Wanted songs: settle what is finished, cancel what runs for nothing or cannot run, collect what needs a lookup.
        var needLookup: [String] = []
        var blocked: [String] = []
        for songID in holders.keys.sorted() {
            if let item = items[songID], let cached = blockedFiles[songID] {
                switch item.state {
                case .waiting(.limit), .waiting(.space):
                    blocked.append(songID)
                    continue
                default:
                    blockedFiles.removeValue(forKey: songID)
                    _ = cached
                }
            }
            if let item = items[songID], case .failed = item.state, attemptsBySong[songID] == nil {
                continue
            }
            if let item = items[songID], case .fetching(let percent) = item.state, percent != 100 {
                continue
            }
            if quotaBlocked, !allowRetry, let item = items[songID], case .waiting(.quota) = item.state {
                continue
            }
            if let existing = rowsBySong[songID] {
                let exists = fileManager.fileExists(atPath: directory.appendingPathComponent(existing.fileName).path)
                if !exists {
                    await files.unreadable(songID: songID)
                    guard !isStopped else { return }
                } else if !existing.isOutdated {
                    items.removeValue(forKey: songID)
                    continue
                }
            }
            if runningIDs.contains(songID) {
                if let blockedWait {
                    await transfers.cancel(songIDs: [songID])
                    guard !isStopped else { return }
                    runningIDs.remove(songID)
                    items[songID] = DownloadItem(state: .waiting(blockedWait))
                } else if items[songID] == nil {
                    items[songID] = DownloadItem(state: .downloading(fraction: nil))
                }
                continue
            }
            if let attempt = attemptsBySong[songID] {
                if let failure = attempt.failure {
                    // A retry may have removed the attempt while this pass was reading the database.
                    if let current = try? library.attempt(songID: songID) {
                        items[songID] = DownloadItem(state: .failed(current.failure ?? failure))
                    }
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
            if let blockedWait {
                items[songID] = DownloadItem(state: .waiting(blockedWait))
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
            guard !isStopped else { return }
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
        var removedIDs: [String] = []
        for songID in unwanted.sorted() {
            if runningIDs.contains(songID) { continue }
            if !anyUnfinished {
                do {
                    try await files.removeDownload(songID: songID)
                } catch {
                    // A closed store deletes nothing more.
                }
                guard !isStopped else { return }
                done.remove(songID)
                removedIDs.append(songID)
            }
            items.removeValue(forKey: songID)
            acquireRequests.removeValue(forKey: songID)
            retriedIDs.remove(songID)
        }
        if !removedIDs.isEmpty, !isStopped {
            onRemoved?(removedIDs)
        }

        // Look up the stored file of songs that need a transfer, batched by source and four at a time.
        if !needLookup.isEmpty || !blocked.isEmpty {
            var lookups: [String: SongLookup] = [:]
            /// Songs that exist on the server without a stored file.
            var missing: Set<String> = []
            /// Songs the server does not know.
            var gone: Set<String> = []
            var lookupFailed: Set<String> = []
            /// Why lookups stopped early, when the server could not be reached.
            var networkWait: DownloadWait?
            let needed = Set(needLookup)
            for (source, ids) in map where source != .songs {
                if networkWait != nil || isStopped || isPaused { break }
                let waitingIDs = ids.filter {
                    needed.contains($0) && lookups[$0] == nil && !missing.contains($0) && !gone.contains($0)
                        && !lookupFailed.contains($0)
                }
                if waitingIDs.isEmpty { continue }
                do {
                    for lookup in try await rest.files(in: source) where needed.contains(lookup.song.id) {
                        if lookup.file != nil {
                            lookups[lookup.song.id] = lookup
                        } else {
                            missing.insert(lookup.song.id)
                        }
                    }
                } catch let error as HSError {
                    // A refused key ends the pass; a list the server no longer has falls back to one
                    // lookup per song.
                    if error == .unauthorized {
                        onUnauthorized?()
                        return
                    }
                    if Self.isUnreachable(error) {
                        networkWait = error == .offline ? .connection : .server
                    }
                } catch {
                    networkWait = .server
                }
                guard !isStopped, !isPaused else { return }
            }
            let remaining = needLookup.filter {
                lookups[$0] == nil && !missing.contains($0) && !gone.contains($0) && !lookupFailed.contains($0)
            }
            var index = 0
            var refusedLookup = false
            while index < remaining.count, networkWait == nil, !isStopped, !isPaused {
                let chunk = Array(remaining[index..<min(index + 4, remaining.count)])
                index += chunk.count
                let stop = await withTaskGroup(of: (String, SongLookup??, HSError?).self, returning: Bool.self) { group in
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
                    var unreachable: HSError?
                    for await (id, value, error) in group {
                        switch value {
                        case .some(.some(let lookup)):
                            if lookup.file != nil {
                                lookups[id] = lookup
                            } else {
                                missing.insert(id)
                            }
                        case .some(.none):
                            gone.insert(id)
                        default:
                            if let error {
                                if error == .unauthorized {
                                    onUnauthorized?()
                                    refusedLookup = true
                                    group.cancelAll()
                                } else if error == .notFound {
                                    gone.insert(id)
                                } else if Self.isUnreachable(error) {
                                    lookupFailed.insert(id)
                                    if unreachable == nil {
                                        unreachable = error
                                        group.cancelAll()
                                    }
                                } else {
                                    lookupFailed.insert(id)
                                }
                            }
                        }
                    }
                    if let unreachable {
                        networkWait = unreachable == .offline ? .connection : .server
                        return true
                    }
                    return false
                }
                if refusedLookup { return }
                if stop { break }
            }
            guard !isStopped, !isPaused else { return }
            let usedBytes: Int64
            do {
                usedBytes = try library.downloadBytes()
            } catch {
                resumeDrainWaiters()
                return
            }
            var reservedBytes: Int64 = 0
            for songID in runningIDs {
                guard let attempt = attemptsBySong[songID] else { continue }
                reservedBytes += Self.expectedBytes(file: attempt.file, isTranscode: attempt.isTranscode)
            }
            var toAcquire: [String] = []
            for id in blocked + needLookup {
                if let item = items[id], case .failed = item.state { continue }
                let file = blockedFiles[id] ?? lookups[id]?.file
                if let file {
                    let delivery = FormatPolicy.downloadDelivery(for: file, quality: quality)
                    let expected = Self.expectedBytes(file: file, isTranscode: delivery == .transcode)
                    if limit > 0, usedBytes + reservedBytes + expected > limit {
                        items[id] = DownloadItem(state: .waiting(.limit))
                        blockedFiles[id] = file
                        continue
                    }
                    if availableBytes() - (reservedBytes + expected) <= Self.minimumFreeBytes {
                        items[id] = DownloadItem(state: .waiting(.space))
                        blockedFiles[id] = file
                        continue
                    }
                    blockedFiles.removeValue(forKey: id)
                    reservedBytes += expected
                    await startTransfer(
                        songID: id,
                        file: file,
                        quality: quality,
                        existingAttempts: attemptsBySong[id]?.attempts ?? 0
                    )
                } else if blockedFiles[id] != nil {
                    continue
                } else if gone.contains(id) {
                    items[id] = DownloadItem(state: .failed(.notOnServer))
                } else if missing.contains(id) {
                    if fetchesAllowed {
                        if quotaBlocked {
                            items[id] = DownloadItem(state: .waiting(.quota))
                        } else if let item = items[id], case .fetching = item.state {
                            // Already being fetched: its progress and events update it.
                            _ = item
                        } else {
                            items[id] = DownloadItem(state: .fetching(percent: nil))
                            toAcquire.append(id)
                        }
                    } else {
                        items[id] = DownloadItem(state: .failed(.notOnServer))
                    }
                } else if let networkWait {
                    items[id] = DownloadItem(state: .waiting(networkWait))
                } else {
                    items[id] = DownloadItem(state: .waiting(networkPath.isSatisfied ? .server : .connection))
                }
            }
            if !toAcquire.isEmpty, !isStopped, !isPaused {
                await requestAcquisitions(ids: toAcquire)
            }
        }
        resumeDrainWaiters()
    }

    /// Why the network path blocks starting a transfer, or nil when it allows one.
    ///
    /// - Parameter allowsCellular: Whether cellular downloads are on.
    /// - Returns: `.connection` without a connection, `.wifi` on an expensive path with cellular off, else nil.
    private func pathWait(allowsCellular: Bool) -> DownloadWait? {
        if !networkPath.isSatisfied { return .connection }
        if networkPath.isExpensive && !allowsCellular { return .wifi }
        return nil
    }

    /// Saves the attempt and hands one transfer to the runner.
    private func startTransfer(
        songID: String,
        file: StoredFile,
        quality: DownloadQuality,
        existingAttempts: Int
    ) async {
        guard !isStopped, !isPaused else { return }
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
                guard !isStopped else { return }
                items.removeValue(forKey: songID)
                done.insert(songID)
                onFinished?(songID)
                return
            }
            guard !isStopped else { return }
            try await library.saveAttempt(attempt)
        } catch {
            return
        }
        guard !isStopped, !isPaused else { return }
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
    ///
    /// A file is deleted only when the server says the song is gone, when its size no longer
    /// matches the stored file, or when the name is not a download name. Any other failure keeps
    /// the file and tries again at the next connect.
    private func recoverDownloads() async {
        let directory = files.downloadsDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names {
            guard !isStopped, !isPaused else { return }
            let url = directory.appendingPathComponent(name)
            guard let parsed = Self.parseDownloadName(name) else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            do {
                let lookup = try await rest.song(id: parsed.songID)
                guard !isStopped, !isPaused else { return }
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
                    try await library.saveRecoveredDownload(
                        key: DownloadSource.songs.key,
                        song: lookup.song,
                        attempt: attempt
                    )
                    guard !isStopped else { return }
                    try await files.finish(songID: parsed.songID)
                    onFinished?(parsed.songID)
                } else {
                    try? FileManager.default.removeItem(at: url)
                }
            } catch let error as HSError {
                if error == .unauthorized { onUnauthorized?() }
                if error == .notFound {
                    try? FileManager.default.removeItem(at: url)
                    continue
                }
                hasRecovered = false
                needsRecovery = true
                return
            } catch {
                hasRecovered = false
                needsRecovery = true
                return
            }
        }
        hasRecovered = true
        needsRecovery = false
        await library.setSetting(false, key: Self.recoveryKey)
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

    /// Resumes everyone waiting for the transfers to drain when none is active, or at once when forced.
    private func resumeDrainWaiters(force: Bool = false) {
        guard force || !hasActiveWork else { return }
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

    /// How many bytes a download of a stored file takes: the file's size, or an Opus transcode at
    /// 256 kbit/s for the song's duration.
    ///
    /// - Parameters:
    ///   - file: The server's stored file.
    ///   - isTranscode: Whether the download is an Opus transcode.
    /// - Returns: The expected size in bytes.
    private static func expectedBytes(file: StoredFile, isTranscode: Bool) -> Int64 {
        if isTranscode {
            return Int64((file.duration * 32_000).rounded(.up))
        }
        return max(0, file.size)
    }

    /// The free space the phone reports it can use for important data at a directory.
    ///
    /// - Parameter url: The directory on the volume to check.
    /// - Returns: The available bytes, or the largest value when the volume cannot be asked.
    package nonisolated static func availableCapacity(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? Int64.max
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

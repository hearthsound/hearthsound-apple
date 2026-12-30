// SPDX-License-Identifier: MPL-2.0
// FetchesModel: the server's active acquisitions, the songs and albums they fetch, and their cancellation.
import Foundation
import HSEvents
import HSModel
import HSNativeAPI
import HSRestAPI
import Observation

/// The songs and albums the server is fetching, shared by the Library row and the Fetches screen.
///
/// The list is read on every connection and resync, also while the screen is closed, and again when the screen
/// opens. A reload drops rows that still held work and are gone from the server's list, and keeps rows whose end
/// was seen and rows an event or a cancel changed while the read ran. The server sends only target ids, so the
/// titles of rows on screen are looked up four at a time and kept for the session.
@MainActor
@Observable
package final class FetchesModel {
    /// How many rows one page asks for: the server's most.
    package static let pageSize = 500
    /// How many titles are looked up at the same time.
    private static let lookupWidth = 4

    /// Where a row's Cancel stands.
    package enum CancelState: Equatable, Sendable {
        /// Nothing was asked, or the last request is over and Cancel is available again.
        case idle
        /// The server was asked; neither its answer nor its event has arrived.
        case cancelling
        /// The request failed; the row says so and Cancel can be tried again.
        case couldNotCancel
        /// The account may not cancel this acquisition.
        case forbidden
    }

    /// One row of the list.
    package struct Row: Identifiable, Equatable, Sendable {
        /// The acquisition id.
        package var id: String { acquisition.id }
        /// The acquisition as last known.
        package var acquisition: Acquisition
        /// Where Cancel stands.
        package var cancel: CancelState

        /// Creates a row.
        ///
        /// - Parameters:
        ///   - acquisition: The acquisition as last known.
        ///   - cancel: Where Cancel stands.
        package init(acquisition: Acquisition, cancel: CancelState = .idle) {
            self.acquisition = acquisition
            self.cancel = cancel
        }

        /// Whether the acquisition ended, so the row shows its result.
        package var isEnded: Bool {
            acquisition.state.isTerminal
        }

        /// The state line of the row: "Cancelling" while a cancellation is in flight, the acquisition's own state
        /// otherwise.
        package var status: StatusMessage {
            if cancel == .cancelling, !isEnded {
                return .cancelling
            }
            return StatusMessage(acquisition: acquisition)
        }
    }

    /// What is known about the song or album a row fetches.
    package enum Lookup: Equatable, Sendable {
        /// The entity's title, artist line and artwork id, when it has an image.
        case known(title: String, artist: String, artworkID: String?)
        /// The lookup found nothing, or could not ask; the row shows a placeholder name.
        case unknown
    }

    /// How one title lookup ended.
    private enum LookupOutcome {
        /// The entity was found, or the server says there is none.
        case answer(Lookup)
        /// The read failed in a way worth trying again after the connection returns.
        case failed
        /// The key was refused; nothing is kept until a new one arrives.
        case refused
    }

    /// The rows, newest first.
    package private(set) var rows: [Row] = []
    /// What is known about each target, keyed by the target's client id.
    private var lookups: [String: Lookup] = [:]
    /// Targets whose lookup failed for now; they show an unknown name and are read again after a list read.
    private var failedLookups: Set<String> = []
    /// Whether the first read is running and nothing is shown yet.
    package private(set) var isLoading = false
    /// Whether the next page is being read.
    package private(set) var isLoadingPage = false
    /// Whether every row of the server's list was read.
    package private(set) var isComplete = false
    /// Whether the list was read at least once.
    package private(set) var hasLoaded = false
    /// The failure of the last read of the first page, or nil when it succeeded.
    package private(set) var error: HSError?
    /// The failure of the last read of a later page, or nil when it succeeded or none was read.
    package private(set) var pageError: HSError?

    /// Called when the server rejects the API key.
    package var onUnauthorized: (() -> Void)?

    private var native: NativeAPI
    private var rest: RestClient
    /// The ids the server's list answered with, for the next page's offset.
    private var listed: Set<String> = []
    /// How many pages the list currently holds.
    private var loadedPages = 0
    /// How far into the server's list the pages read so far reach.
    private var nextOffset = 0
    /// Counts list reads, so an older answer never replaces a newer one.
    private var listGeneration = 0
    /// Counts changes made by events and cancel answers, so a read never undoes one that arrived while it ran.
    private var localChangeCounter = 0
    /// When each row was last changed locally, by its acquisition id.
    private var locallyChangedAt: [String: Int] = [:]
    /// Whether the run of list reads should read once more.
    private var refreshWanted = false
    /// The task running list reads, which a cancelled caller does not stop.
    private var refreshTask: Task<Void, Never>?
    /// Whether the run of page reads should read once more after a refresh discarded its answer.
    private var pageDiscarded = false
    /// The task reading the next page, which a cancelled caller does not stop.
    private var pageTask: Task<Void, Never>?
    /// Whether a lookup was refused for the key and waits for a new one.
    private var lookupBlocked = false
    /// The acquisition ids of the rows on screen, whose titles are wanted.
    private var onScreen: Set<String> = []
    /// The targets whose titles are being looked up.
    private var running: Set<String> = []
    /// Whether the owner signed out; nothing more is read or written.
    private var stopped = false

    /// Creates the model.
    ///
    /// - Parameters:
    ///   - native: The native API client, for album lookups.
    ///   - rest: The REST client, for the list, cancellation and song lookups.
    package init(native: NativeAPI, rest: RestClient) {
        self.native = native
        self.rest = rest
    }

    /// Replaces the clients after the account's API key changed, and looks up titles that were refused or failed.
    ///
    /// - Parameters:
    ///   - native: The native API client carrying the new key.
    ///   - rest: The REST client carrying the new key.
    package func update(native: NativeAPI, rest: RestClient) {
        self.native = native
        self.rest = rest
        lookupBlocked = false
        failedLookups.removeAll()
        startLookups()
    }

    /// Forgets the list and every title, for sign-out.
    package func stop() {
        stopped = true
        listGeneration += 1
        refreshWanted = false
        refreshTask?.cancel()
        refreshTask = nil
        pageTask?.cancel()
        pageTask = nil
        pageDiscarded = false
        rows = []
        lookups = [:]
        failedLookups = []
        listed = []
        locallyChangedAt = [:]
        onScreen = []
        running = []
        isLoading = false
        isLoadingPage = false
        isComplete = false
        hasLoaded = false
        error = nil
        pageError = nil
        nextOffset = 0
        loadedPages = 0
    }

    /// How many rows still hold work, for the number beside Fetches.
    package var count: Int {
        rows.reduce(0) { $0 + ($1.isEnded ? 0 : 1) }
    }

    /// What is known about a target: the title, `unknown` when its name could not be read, or nil while the lookup
    /// has not answered.
    ///
    /// - Parameter target: The target's client id.
    /// - Returns: The lookup's answer, when there is one.
    package func lookup(for target: String) -> Lookup? {
        if let lookup = lookups[target] {
            return lookup
        }
        return failedLookups.contains(target) ? .unknown : nil
    }

    /// Called when the list screen opens: rows whose end was seen while the list was closed leave, and the list is
    /// read again.
    package func screenAppeared() async {
        guard !stopped else { return }
        rows.removeAll { $0.isEnded }
        await refresh()
    }

    /// Reads the active list from the start, keeping rows whose end was seen and rows changed locally since the
    /// read began.
    ///
    /// A call made while a read runs asks for one more read after it.
    package func refresh() async {
        guard !stopped else { return }
        refreshWanted = true
        while refreshWanted, !stopped {
            if let refreshTask {
                await refreshTask.value
            } else {
                let task = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.refreshTask = nil }
                    await self.drainRefreshes()
                }
                refreshTask = task
                await task.value
            }
        }
    }

    /// Reads the first page as often as it was asked for.
    private func drainRefreshes() async {
        while refreshWanted, !stopped {
            refreshWanted = false
            await readList()
        }
    }

    /// Reads the active list, as many pages as it showed before, and replaces the rows.
    private func readList() async {
        listGeneration += 1
        let generation = listGeneration
        let marker = localChangeCounter
        if rows.isEmpty {
            isLoading = true
        }
        // A reload reads as many pages as the list held before, so it does not cut the list back to one page.
        let pages = max(1, loadedPages)
        var read: [Acquisition] = []
        var offset = 0
        var pagesRead = 0
        var complete = false
        do {
            for _ in 0..<pages {
                let page = try await rest.acquisitions(count: Self.pageSize, offset: offset)
                guard generation == listGeneration else { return }
                guard !stopped else {
                    isLoading = false
                    return
                }
                pagesRead += 1
                read.append(contentsOf: page)
                offset += page.count
                if page.count < Self.pageSize {
                    complete = true
                    break
                }
            }
            guard generation == listGeneration else { return }
            guard !stopped else {
                isLoading = false
                return
            }
            isLoading = false
            error = nil
            pageError = nil
            hasLoaded = true
            loadedPages = pagesRead
            nextOffset = read.count
            isComplete = complete
            applyRead(read, marker: marker)
            listed.formUnion(read.map(\.id))
            listed.formIntersection(Set(rows.map(\.id)))
            failedLookups.removeAll()
            lookupBlocked = false
            startLookups()
        } catch let failure as HSError {
            guard generation == listGeneration else { return }
            isLoading = false
            guard !stopped, failure != .cancelled else { return }
            error = failure
            if failure == .unauthorized {
                onUnauthorized?()
            }
        } catch {
            guard generation == listGeneration else { return }
            isLoading = false
            guard !stopped, !Task.isCancelled else { return }
            self.error = .server(status: 0)
        }
    }

    /// Replaces the rows with the answer, keeping ended rows and rows changed locally since `marker`.
    ///
    /// - Parameters:
    ///   - acquisitions: The answer of the server, newest first.
    ///   - marker: The local change count when the read began.
    private func applyRead(_ acquisitions: [Acquisition], marker: Int) {
        let answered = Set(acquisitions.map(\.id))
        let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        var updated: [Row] = []
        updated.reserveCapacity(acquisitions.count + rows.count)
        for acquisition in acquisitions {
            guard let old = previous[acquisition.id] else {
                updated.append(Row(acquisition: acquisition))
                continue
            }
            let changedWhileReading = (locallyChangedAt[acquisition.id] ?? 0) > marker
            if changedWhileReading || old.cancel == .cancelling || (old.isEnded && !acquisition.state.isTerminal) {
                // An event or a cancel answer is newer than this answer, and a seen end is never undone.
                updated.append(old)
            } else {
                var row = Row(acquisition: acquisition)
                if !acquisition.state.isTerminal {
                    row.cancel = old.cancel
                }
                updated.append(row)
            }
        }
        for row in rows where !answered.contains(row.id) {
            let changedWhileReading = (locallyChangedAt[row.id] ?? 0) > marker
            if row.isEnded || row.cancel == .cancelling || changedWhileReading {
                updated.append(row)
            }
        }
        rows = updated
        let ids = Set(updated.map(\.id))
        locallyChangedAt = locallyChangedAt.filter { ids.contains($0.key) }
        onScreen.formIntersection(ids)
    }

    /// Reads the next page when the end of the list comes into view.
    package func loadNextPage() async {
        guard pageError == nil else { return }
        await runNextPage()
    }

    /// Asks for the failed next page again.
    package func retryNextPage() async {
        pageError = nil
        await runNextPage()
    }

    /// Starts a page read, or waits for the one running, and reads again when a refresh discarded it.
    private func runNextPage() async {
        guard !stopped, hasLoaded, !isComplete else { return }
        while !stopped, hasLoaded, !isComplete, pageError == nil {
            if let pageTask {
                await pageTask.value
            } else {
                let task = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.pageTask = nil }
                    await self.fetchNextPage()
                }
                pageTask = task
                await task.value
            }
            guard pageDiscarded else { return }
            pageDiscarded = false
        }
    }

    /// Reads the next page and appends its unseen rows.
    ///
    /// The offset asks from no later than the rows still listed, so rows the server dropped since the first page
    /// do not make it skip unseen ones; repeats are skipped by id.
    private func fetchNextPage() async {
        guard !stopped, hasLoaded, !isComplete else { return }
        let generation = listGeneration
        let offset = min(nextOffset, activeListedCount)
        isLoadingPage = true
        defer { isLoadingPage = false }
        do {
            let page = try await rest.acquisitions(count: Self.pageSize, offset: offset)
            guard !stopped, generation == listGeneration else {
                if generation != listGeneration {
                    pageDiscarded = true
                }
                return
            }
            appendPage(page)
            pageError = nil
            loadedPages += 1
            nextOffset = offset + page.count
            if page.count < Self.pageSize {
                isComplete = true
            }
        } catch let failure as HSError {
            guard !stopped, generation == listGeneration else {
                if generation != listGeneration {
                    pageDiscarded = true
                }
                return
            }
            guard failure != .cancelled else { return }
            pageError = failure
            if failure == .unauthorized {
                onUnauthorized?()
            }
        } catch {
            guard !stopped, generation == listGeneration else {
                if generation != listGeneration {
                    pageDiscarded = true
                }
                return
            }
            guard !Task.isCancelled else { return }
            pageError = .server(status: 0)
        }
    }

    /// How many on-screen rows that came from the server's list still hold work.
    private var activeListedCount: Int {
        rows.reduce(0) { $0 + ((!$1.isEnded && listed.contains($1.id)) ? 1 : 0) }
    }

    /// Appends the rows of a later page that are not already shown.
    ///
    /// - Parameter acquisitions: The page of the server.
    private func appendPage(_ acquisitions: [Acquisition]) {
        var known = Set(rows.map(\.id))
        for acquisition in acquisitions where known.insert(acquisition.id).inserted {
            rows.append(Row(acquisition: acquisition))
            listed.insert(acquisition.id)
        }
    }

    /// Applies one server event: updates its row, or adds an unknown acquisition on top as the newest.
    ///
    /// - Parameter event: The event to apply.
    package func apply(_ event: ServerEvent) {
        guard case .acquisitionUpdated(let acquisition) = event else { return }
        guard !stopped else { return }
        if let index = rows.firstIndex(where: { $0.id == acquisition.id }) {
            if rows[index].isEnded, !acquisition.state.isTerminal {
                // A late event never undoes a seen end.
                return
            }
            rows[index].acquisition = acquisition
            if acquisition.state.isTerminal {
                rows[index].cancel = .idle
            }
        } else {
            rows.insert(Row(acquisition: acquisition), at: 0)
        }
        touch(acquisition.id)
    }

    /// Cancels one acquisition.
    ///
    /// The row shows "Cancelling" until the server's answer or event arrives, then "Cancelled". A failure is shown
    /// on the row and Cancel is available again; a refused key opens Sign In.
    ///
    /// - Parameter id: The acquisition id.
    package func cancel(_ id: String) async {
        guard let index = rows.firstIndex(where: { $0.id == id }),
              !rows[index].isEnded,
              rows[index].cancel != .cancelling
        else { return }
        rows[index].cancel = .cancelling
        do {
            try await rest.cancelAcquisition(id: id)
            guard !stopped, let current = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[current].cancel = .idle
            if !rows[current].isEnded {
                // The answer arrived before the event: the row shows Cancelled now.
                rows[current].acquisition = Self.cancelled(rows[current].acquisition)
                touch(id)
            }
        } catch let failure as HSError {
            guard !stopped, let current = rows.firstIndex(where: { $0.id == id }) else { return }
            if rows[current].isEnded {
                rows[current].cancel = .idle
                return
            }
            if failure == .unauthorized {
                rows[current].cancel = .idle
                onUnauthorized?()
            } else if case .forbidden = failure {
                rows[current].cancel = .forbidden
            } else {
                rows[current].cancel = .couldNotCancel
            }
        } catch {
            guard !stopped, let current = rows.firstIndex(where: { $0.id == id }), !rows[current].isEnded else {
                return
            }
            rows[current].cancel = .couldNotCancel
        }
    }

    /// Notes that a row is on screen, so its title is looked up when it is not known yet.
    ///
    /// - Parameter id: The acquisition id.
    package func rowAppeared(_ id: String) {
        guard rows.contains(where: { $0.id == id }) else { return }
        onScreen.insert(id)
        startLookups()
    }

    /// Notes that a row left the screen; titles are only looked up for rows on screen.
    ///
    /// - Parameter id: The acquisition id.
    package func rowDisappeared(_ id: String) {
        onScreen.remove(id)
    }

    /// Notes that the row changed outside a list answer, so a read that began earlier never undoes it.
    ///
    /// - Parameter id: The acquisition id.
    private func touch(_ id: String) {
        localChangeCounter += 1
        locallyChangedAt[id] = localChangeCounter
    }

    /// The acquisition as it is after a successful cancellation.
    ///
    /// - Parameter acquisition: The acquisition before it ended.
    /// - Returns: The same acquisition in the cancelled state.
    private static func cancelled(_ acquisition: Acquisition) -> Acquisition {
        Acquisition(
            id: acquisition.id,
            targetID: acquisition.targetID,
            state: .cancelled,
            percent: acquisition.percent,
            awaitingSource: acquisition.awaitingSource,
            parkReason: acquisition.parkReason,
            fastStart: acquisition.fastStart,
            progressive: acquisition.progressive,
            failureReason: acquisition.failureReason,
            failureDetail: acquisition.failureDetail
        )
    }

    /// Starts lookups for on-screen rows whose titles are not known yet, four at a time.
    private func startLookups() {
        guard !lookupBlocked else { return }
        while !stopped, running.count < Self.lookupWidth, let target = nextTarget() {
            running.insert(target)
            Task { [weak self] in
                guard let self else { return }
                let outcome = await self.lookUp(target)
                self.finishedLookup(target, outcome)
            }
        }
    }

    /// The target of the first on-screen row whose title is neither known nor being read.
    ///
    /// A lookup that failed for now is skipped until the next list read clears the failures.
    ///
    /// - Returns: The target's client id, or nil when every on-screen row wants nothing.
    private func nextTarget() -> String? {
        for row in rows where onScreen.contains(row.id) {
            let target = row.acquisition.targetID
            if lookups[target] == nil, !failedLookups.contains(target), !running.contains(target) {
                return target
            }
        }
        return nil
    }

    /// Records a finished lookup and starts the next one.
    ///
    /// - Parameters:
    ///   - target: The target id the lookup read.
    ///   - outcome: How the lookup ended.
    private func finishedLookup(_ target: String, _ outcome: LookupOutcome) {
        running.remove(target)
        guard !stopped else { return }
        switch outcome {
        case .answer(let lookup):
            lookups[target] = lookup
            failedLookups.remove(target)
        case .failed:
            failedLookups.insert(target)
        case .refused:
            lookupBlocked = true
        }
        startLookups()
    }

    /// Reads the title of one target: a song from `getSong`, an album from its page.
    ///
    /// - Parameter target: The target's client id (`tr_...` or `al_...`).
    /// - Returns: How the lookup ended.
    private func lookUp(_ target: String) async -> LookupOutcome {
        if target.hasPrefix("al_") {
            do {
                let page = try await native.albumPage(id: target)
                return .answer(.known(title: page.detail.title, artist: page.detail.artistLine, artworkID: page.detail.id))
            } catch let failure as HSError {
                if failure == .unauthorized {
                    onUnauthorized?()
                    return .refused
                }
                return failure == .notFound ? .answer(.unknown) : .failed
            } catch {
                return .failed
            }
        }
        do {
            guard let lookup = try await rest.song(id: target) else { return .answer(.unknown) }
            let song = lookup.song
            return .answer(.known(
                title: song.title,
                artist: song.artistLine,
                artworkID: song.hasImage ? song.artworkID : nil
            ))
        } catch let failure as HSError {
            if failure == .unauthorized {
                onUnauthorized?()
                return .refused
            }
            return failure == .notFound ? .answer(.unknown) : .failed
        } catch {
            return .failed
        }
    }
}

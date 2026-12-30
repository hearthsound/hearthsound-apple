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
/// was seen, so a finished fetch shows its result until the list is opened again. The server sends only target
/// ids, so the titles of rows on screen are looked up four at a time and kept for the session.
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
        /// The lookup found nothing or failed; the row shows a placeholder name.
        case unknown
    }

    /// The rows, newest first.
    package private(set) var rows: [Row] = []
    /// What is known about each target, keyed by the target's client id.
    package private(set) var lookups: [String: Lookup] = [:]
    /// Whether the first page is being read and nothing is shown yet.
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
    /// How many rows the server was asked to skip for the next page.
    private var nextOffset = 0
    /// Counts list reads, so an older answer never replaces a newer one.
    private var listGeneration = 0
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

    /// Replaces the clients after the account's API key changed, and looks up titles that were refused.
    ///
    /// - Parameters:
    ///   - native: The native API client carrying the new key.
    ///   - rest: The REST client carrying the new key.
    package func update(native: NativeAPI, rest: RestClient) {
        self.native = native
        self.rest = rest
        lookupBlocked = false
        startLookups()
    }

    /// Forgets the list and every title, for sign-out.
    package func stop() {
        stopped = true
        listGeneration += 1
        rows = []
        lookups = [:]
        onScreen = []
        running = []
        isLoading = false
        isLoadingPage = false
        isComplete = false
        hasLoaded = false
        error = nil
        pageError = nil
        nextOffset = 0
    }

    /// How many rows still hold work, for the number beside Fetches.
    package var count: Int {
        rows.reduce(0) { $0 + ($1.isEnded ? 0 : 1) }
    }

    /// Called when the list screen opens: rows whose end was seen while the list was closed leave, and the list is
    /// read again.
    package func screenAppeared() async {
        guard !stopped else { return }
        rows.removeAll { $0.isEnded }
        await refresh()
    }

    /// Reads the first page of the server's active acquisitions, keeping rows whose end was seen and are gone from
    /// the answer.
    ///
    /// A call made while an earlier read runs replaces its answer.
    package func refresh() async {
        guard !stopped else { return }
        listGeneration += 1
        let generation = listGeneration
        if rows.isEmpty {
            isLoading = true
        }
        do {
            let page = try await rest.acquisitions(count: Self.pageSize, offset: 0)
            guard !stopped, generation == listGeneration else { return }
            applyFirstPage(page)
            isLoading = false
            error = nil
            pageError = nil
            hasLoaded = true
            nextOffset = page.count
            isComplete = page.count < Self.pageSize
            lookupBlocked = false
            startLookups()
        } catch let failure as HSError {
            guard !stopped, generation == listGeneration else { return }
            isLoading = false
            error = failure
            if failure == .unauthorized {
                onUnauthorized?()
            }
        } catch {
            guard !stopped, generation == listGeneration, !Task.isCancelled else { return }
            isLoading = false
            self.error = .server(status: 0)
        }
    }

    /// Reads the next page when the end of the list comes into view.
    package func loadNextPage() async {
        guard pageError == nil else { return }
        await fetchNextPage()
    }

    /// Asks for the failed next page again.
    package func retryNextPage() async {
        pageError = nil
        await fetchNextPage()
    }

    /// Reads the next page and appends its unseen rows.
    private func fetchNextPage() async {
        guard !stopped, hasLoaded, !isComplete, !isLoadingPage else { return }
        isLoadingPage = true
        defer { isLoadingPage = false }
        let generation = listGeneration
        let offset = nextOffset
        do {
            let page = try await rest.acquisitions(count: Self.pageSize, offset: offset)
            guard !stopped, generation == listGeneration else { return }
            appendPage(page)
            pageError = nil
            nextOffset = offset + page.count
            if page.count < Self.pageSize {
                isComplete = true
            }
        } catch let failure as HSError {
            guard !stopped, generation == listGeneration else { return }
            pageError = failure
            if failure == .unauthorized {
                onUnauthorized?()
            }
        } catch {
            guard !stopped, generation == listGeneration, !Task.isCancelled else { return }
            pageError = .server(status: 0)
        }
    }

    /// Replaces the rows with the first page, keeping ended rows the answer no longer has.
    ///
    /// - Parameter acquisitions: The answer of the server, newest first.
    private func applyFirstPage(_ acquisitions: [Acquisition]) {
        let answered = Set(acquisitions.map(\.id))
        let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        var updated: [Row] = []
        updated.reserveCapacity(acquisitions.count + rows.count)
        for acquisition in acquisitions {
            var row = Row(acquisition: acquisition)
            if let old = previous[acquisition.id], !acquisition.state.isTerminal {
                // A cancellation in flight, or a refusal shown on the row, stays until the row ends.
                row.cancel = old.cancel
            }
            updated.append(row)
        }
        updated.append(contentsOf: rows.filter { $0.isEnded && !answered.contains($0.id) })
        rows = updated
        onScreen.formIntersection(Set(rows.map(\.id)))
    }

    /// Appends the rows of a later page that are not already shown.
    ///
    /// - Parameter acquisitions: The page of the server.
    private func appendPage(_ acquisitions: [Acquisition]) {
        var known = Set(rows.map(\.id))
        for acquisition in acquisitions where known.insert(acquisition.id).inserted {
            rows.append(Row(acquisition: acquisition))
        }
    }

    /// Applies one server event: updates its row, or adds an unknown acquisition on top as the newest.
    ///
    /// - Parameter event: The event to apply.
    package func apply(_ event: ServerEvent) {
        guard case .acquisitionUpdated(let acquisition) = event else { return }
        guard !stopped else { return }
        if let index = rows.firstIndex(where: { $0.id == acquisition.id }) {
            rows[index].acquisition = acquisition
            if acquisition.state.isTerminal {
                rows[index].cancel = .idle
            }
        } else {
            rows.insert(Row(acquisition: acquisition), at: 0)
        }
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
                let lookup = await self.lookUp(target)
                self.finishedLookup(target, lookup)
            }
        }
    }

    /// The target of the first on-screen row whose title is neither known nor being read.
    ///
    /// - Returns: The target's client id, or nil when every on-screen row wants nothing.
    private func nextTarget() -> String? {
        for row in rows where onScreen.contains(row.id) {
            let target = row.acquisition.targetID
            if lookups[target] == nil, !running.contains(target) {
                return target
            }
        }
        return nil
    }

    /// Records a finished lookup and starts the next one.
    ///
    /// - Parameters:
    ///   - target: The target id the lookup read.
    ///   - lookup: What was found, or nil when the key was refused and the read must not be kept.
    private func finishedLookup(_ target: String, _ lookup: Lookup?) {
        running.remove(target)
        guard !stopped else { return }
        if let lookup {
            lookups[target] = lookup
        }
        startLookups()
    }

    /// Reads the title of one target: a song from `getSong`, an album from its page.
    ///
    /// - Parameter target: The target's client id (`tr_...` or `al_...`).
    /// - Returns: What the target is, or nil when the key was refused.
    private func lookUp(_ target: String) async -> Lookup? {
        if target.hasPrefix("al_") {
            do {
                let page = try await native.albumPage(id: target)
                return .known(title: page.detail.title, artist: page.detail.artistLine, artworkID: page.detail.id)
            } catch let failure as HSError {
                if failure == .unauthorized {
                    lookupBlocked = true
                    onUnauthorized?()
                    return nil
                }
                return .unknown
            } catch {
                return .unknown
            }
        }
        do {
            guard let lookup = try await rest.song(id: target) else { return .unknown }
            let song = lookup.song
            return .known(
                title: song.title,
                artist: song.artistLine,
                artworkID: song.hasImage ? song.artworkID : nil
            )
        } catch let failure as HSError {
            if failure == .unauthorized {
                lookupBlocked = true
                onUnauthorized?()
                return nil
            }
            return .unknown
        } catch {
            return .unknown
        }
    }
}

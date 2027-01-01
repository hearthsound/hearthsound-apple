// SPDX-License-Identifier: MPL-2.0
// SearchModel: the debounced search over songs, albums and artists, and its Top Result.
import Foundation
import HSEvents
import HSModel
import HSNativeAPI
import HSPlayback
import HSTransport
import Observation

/// The entity the Top Result card promotes.
package enum TopResult: Sendable, Equatable {
    /// An artist.
    case artist(Artist)
    /// An album.
    case album(Album)
    /// A song.
    case song(Song)

    /// The entity's client id.
    package var id: String {
        switch self {
        case .artist(let artist): return artist.id
        case .album(let album): return album.id
        case .song(let song): return song.id
        }
    }

    /// The entity's name.
    package var name: String {
        switch self {
        case .artist(let artist): return artist.name
        case .album(let album): return album.title
        case .song(let song): return song.title
        }
    }
}

/// One search answer across songs, albums and artists.
package struct SearchResults: Sendable, Equatable {
    /// The matching songs.
    package var songs: [Song]
    /// The matching albums.
    package var albums: [Album]
    /// The matching artists.
    package var artists: [Artist]
    /// The entity with the highest score, when any matched.
    package var top: TopResult?

    /// Creates a search answer.
    package init(songs: [Song] = [], albums: [Album] = [], artists: [Artist] = [], top: TopResult? = nil) {
        self.songs = songs
        self.albums = albums
        self.artists = artists
        self.top = top
    }

    /// Whether nothing matched.
    package var isEmpty: Bool {
        songs.isEmpty && albums.isEmpty && artists.isEmpty
    }
}

/// The debounced search over the server's song, album and artist index.
@MainActor
@Observable
package final class SearchModel {
    /// The state of the current search.
    package enum State: Sendable, Equatable {
        /// No text is entered.
        case idle
        /// A search is due or running.
        case loading
        /// The entities that matched.
        case results(SearchResults)
        /// The search matched nothing.
        case empty
        /// The search failed.
        case failed
    }

    /// The current search state.
    package private(set) var state: State = .idle
    /// Whether the catalog sources did not answer in time.
    package private(set) var incomplete = false
    /// Whether the account may acquire remote songs.
    package var canAcquire: Bool
    /// Whether a song may start playing now, by the session's rule. Nil keeps the plain rule.
    package var canPlay: ((Song) -> Bool)?
    /// The waiting offline changes to show over every new answer.
    package var waitingChanges: (() -> [EntityChange])?
    /// Called when a request is rejected as unauthorized.
    package var onUnauthorized: (() -> Void)?

    /// The search text; setting it starts the debounced search.
    package var query: String {
        get { queryText }
        set {
            if newValue == queryText { return }
            queryText = newValue
            scheduleSearch(trimmed: newValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private var queryText = ""
    private var native: NativeAPI
    private let playback: PlaybackController
    private let clock: any HSTiming
    private let log: HSLog
    private var generation = 0
    private var debounceTask: Task<Void, Never>?

    /// Creates a search model.
    ///
    /// - Parameters:
    ///   - native: The native API client.
    ///   - playback: The playback controller used when a row is played.
    ///   - canAcquire: Whether the account may acquire remote songs.
    ///   - clock: The clock for the 300 ms debounce.
    ///   - log: The package log.
    package init(
        native: NativeAPI,
        playback: PlaybackController,
        canAcquire: Bool,
        clock: any HSTiming = SystemTiming(),
        log: HSLog = .live
    ) {
        self.native = native
        self.playback = playback
        self.canAcquire = canAcquire
        self.clock = clock
        self.log = log
    }

    /// Replaces the API client and acquisition permission after a key change.
    ///
    /// - Parameters:
    ///   - native: The new native API client.
    ///   - canAcquire: Whether the account may acquire remote songs.
    package func update(native: NativeAPI, canAcquire: Bool) {
        self.native = native
        self.canAcquire = canAcquire
    }

    /// Chooses the Top Result of an answer: the highest score, with artists
    /// before albums before songs on a tie, and the server order after that.
    ///
    /// - Parameters:
    ///   - artists: The matching artists, in server order.
    ///   - albums: The matching albums, in server order.
    ///   - songs: The matching songs, in server order.
    ///   - scores: Each entity's relevance score, by id.
    /// - Returns: The Top Result, or nil when nothing matched.
    package nonisolated static func topResult(
        artists: [Artist],
        albums: [Album],
        songs: [Song],
        scores: [String: Double]
    ) -> TopResult? {
        var best: (score: Double, result: TopResult)?
        for artist in artists {
            let score = scores[artist.id] ?? 0
            if best == nil || score > best!.score {
                best = (score, .artist(artist))
            }
        }
        for album in albums {
            let score = scores[album.id] ?? 0
            if best == nil || score > best!.score {
                best = (score, .album(album))
            }
        }
        for song in songs {
            let score = scores[song.id] ?? 0
            if best == nil || score > best!.score {
                best = (score, .song(song))
            }
        }
        return best?.result
    }

    /// Plays a row's song list starting at that song.
    ///
    /// Every song of the current answer is the queue, so the next songs follow
    /// the answer's order. A remote song is not playable without the
    /// acquisition permission or in a build without on-demand acquisition.
    ///
    /// - Parameter song: The row that was tapped.
    package func play(_ song: Song) {
        guard case .results(let results) = state,
              let index = results.songs.firstIndex(where: { $0.id == song.id })
        else { return }
        let target = results.songs[index]
        if let canPlay {
            guard canPlay(target) else { return }
        } else if !target.availability.isStored {
            guard canAcquire, AcquisitionService.isAvailable else { return }
        }
        playback.play(results.songs, startingAt: index, source: .track(target.id))
    }

    /// Applies an optimistic feedback or library change to the matching rows.
    ///
    /// - Parameter change: The change to apply.
    package func apply(_ change: EntityChange) {
        guard case .results(var results) = state else { return }
        var changed = false
        for index in results.songs.indices where results.songs[index].id == change.id {
            results.songs[index] = results.songs[index].applying(change)
            changed = true
        }
        for index in results.albums.indices where results.albums[index].id == change.id {
            var album = results.albums[index]
            if let inLibrary = change.inLibrary {
                album = album.withInLibrary(inLibrary)
            }
            results.albums[index] = album
            changed = true
        }
        for index in results.artists.indices where results.artists[index].id == change.id {
            var artist = results.artists[index]
            if let inLibrary = change.inLibrary {
                artist = artist.withInLibrary(inLibrary)
            }
            results.artists[index] = artist
            changed = true
        }
        if case .artist(let artist) = results.top, artist.id == change.id,
           let inLibrary = change.inLibrary {
            results.top = .artist(artist.withInLibrary(inLibrary))
            changed = true
        }
        if case .album(let album) = results.top, album.id == change.id,
           let inLibrary = change.inLibrary {
            results.top = .album(album.withInLibrary(inLibrary))
            changed = true
        }
        if case .song(let song) = results.top, song.id == change.id {
            results.top = .song(song.applying(change))
            changed = true
        }
        if changed {
            state = .results(results)
        }
    }

    /// Shows the waiting offline changes over the current answer.
    private func applyWaitingChanges() {
        guard case .results = state, let waitingChanges else { return }
        for change in waitingChanges() {
            apply(change)
        }
    }

    /// Updates rows from an event.
    ///
    /// - Parameter event: The event to apply.
    package func apply(_ event: ServerEvent) {
        switch event {
        case .trackAvailability(let songID, let availability):
            guard case .results(var results) = state,
                  let index = results.songs.firstIndex(where: { $0.id == songID })
            else { return }
            results.songs[index] = results.songs[index].withAvailability(availability)
            if case .song(let top) = results.top, top.id == songID {
                results.top = .song(results.songs[index])
            }
            state = .results(results)
        case .acquisitionUpdated(let acquisition):
            let id = acquisition.targetID
            guard case .results(var results) = state,
                  let index = results.songs.firstIndex(where: { $0.id == id })
            else { return }
            let availability: Availability
            switch acquisition.state {
            case .completed:
                availability = .local
            case .failed, .cancelled:
                availability = .unavailable
            default:
                availability = .acquiring
            }
            results.songs[index] = results.songs[index].withAvailability(availability)
            if case .song(let top) = results.top, top.id == id {
                results.top = .song(results.songs[index])
            }
            state = .results(results)
        default:
            break
        }
    }

    /// Repeats the current search after lost events, keeping rows on failure.
    package func resync() {
        guard case .results = state else { return }
        let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let expected = generation
        Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await self.native.search(
                    trimmed,
                    kinds: [.artists, .albums, .tracks],
                    limit: 30
                )
                guard expected == self.generation, case .results = self.state else { return }
                self.incomplete = page.incomplete
                self.state = Self.resultsState(from: page) ?? .empty
                self.applyWaitingChanges()
            } catch let error as HSError {
                guard expected == self.generation else { return }
                if error == .unauthorized {
                    self.onUnauthorized?()
                }
            } catch {
                return
            }
        }
    }

    /// Starts or cancels the 300 ms debounce for a trimmed text.
    private func scheduleSearch(trimmed: String) {
        debounceTask?.cancel()
        generation += 1
        let current = generation
        incomplete = false
        if trimmed.isEmpty {
            state = .idle
            debounceTask = nil
            return
        }
        state = .loading
        debounceTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: 0.3)
            } catch {
                return
            }
            guard current == self.generation else { return }
            await self.performSearch(trimmed, generation: current)
        }
    }

    /// Runs the search and drops an answer that is no longer current.
    private func performSearch(_ text: String, generation expected: Int) async {
        do {
            let page = try await native.search(
                text,
                kinds: [.artists, .albums, .tracks],
                limit: 30
            )
            guard expected == generation else { return }
            incomplete = page.incomplete
            state = Self.resultsState(from: page) ?? .empty
            applyWaitingChanges()
        } catch let error as HSError {
            guard expected == generation else { return }
            if error == .unauthorized { onUnauthorized?() }
            state = .failed
        } catch {
            guard expected == generation else { return }
            state = .failed
        }
    }

    /// Builds the results state of one search page, or nil when nothing matched.
    private static func resultsState(from page: SearchPage) -> State? {
        if page.songs.isEmpty && page.albums.isEmpty && page.artists.isEmpty {
            return nil
        }
        let top = topResult(
            artists: page.artists,
            albums: page.albums,
            songs: page.songs,
            scores: page.scores
        )
        return .results(SearchResults(
            songs: page.songs,
            albums: page.albums,
            artists: page.artists,
            top: top
        ))
    }
}

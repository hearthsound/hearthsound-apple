// SPDX-License-Identifier: MPL-2.0
// SearchModel: the debounced song search and its row updates.
import Foundation
import HSEvents
import HSModel
import HSNativeAPI
import HSPlayback
import HSTransport
import Observation

/// The debounced search over the server's song index.
@MainActor
@Observable
package final class SearchModel {
    /// The state of the current search.
    package enum State: Sendable, Equatable {
        /// No text is entered.
        case idle
        /// A search is due or running.
        case loading
        /// The songs that matched.
        case results([Song])
        /// The search matched nothing.
        case empty
        /// The search failed.
        case failed
    }

    /// The current search state.
    package private(set) var state: State = .idle
    /// Whether the catalog sources did not answer in time.
    package private(set) var incomplete = false
    /// The latest acquisition seen for each row, for progress display.
    package private(set) var acquisitions: [String: Acquisition] = [:]
    /// Whether the account may acquire remote songs.
    package var canAcquire: Bool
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

    /// Plays a row's result list starting at that song.
    ///
    /// A remote song is not playable without the acquisition permission or in
    /// a build without on-demand acquisition.
    ///
    /// - Parameter song: The row that was tapped.
    package func play(_ song: Song) {
        guard case .results(let songs) = state,
              let index = songs.firstIndex(where: { $0.id == song.id })
        else { return }
        let target = songs[index]
        if !target.availability.isStored {
            guard canAcquire, AcquisitionService.isAvailable else { return }
        }
        playback.play(songs, startingAt: index, source: .track(target.id))
    }

    /// Updates rows from an event.
    ///
    /// - Parameter event: The event to apply.
    package func apply(_ event: ServerEvent) {
        switch event {
        case .trackAvailability(let songID, let availability):
            guard case .results(let songs) = state,
                  let index = songs.firstIndex(where: { $0.id == songID })
            else { return }
            var updated = songs
            updated[index] = Self.updating(songs[index], availability: availability)
            state = .results(updated)
        case .acquisitionUpdated(let acquisition):
            let id = acquisition.targetID
            guard case .results(let songs) = state,
                  let index = songs.firstIndex(where: { $0.id == id })
            else { return }
            var updated = songs
            let availability: Availability
            switch acquisition.state {
            case .completed:
                availability = .local
                acquisitions.removeValue(forKey: id)
            case .failed, .cancelled:
                availability = .unavailable
                acquisitions.removeValue(forKey: id)
            default:
                availability = .acquiring
                acquisitions[id] = acquisition
            }
            updated[index] = Self.updating(songs[index], availability: availability)
            state = .results(updated)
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
                let result = try await self.native.searchSongs(trimmed)
                guard expected == self.generation, case .results = self.state else { return }
                self.incomplete = result.incomplete
                self.acquisitions = [:]
                self.state = result.songs.isEmpty ? .empty : .results(result.songs)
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
            acquisitions = [:]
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
            let result = try await native.searchSongs(text)
            guard expected == generation else { return }
            incomplete = result.incomplete
            acquisitions = [:]
            state = result.songs.isEmpty ? .empty : .results(result.songs)
        } catch let error as HSError {
            guard expected == generation else { return }
            if error == .unauthorized { onUnauthorized?() }
            state = .failed
        } catch {
            guard expected == generation else { return }
            state = .failed
        }
    }

    /// Returns a copy of a song with a new availability.
    private static func updating(_ song: Song, availability: Availability) -> Song {
        Song(
            id: song.id,
            title: song.title,
            artists: song.artists,
            albumID: song.albumID,
            albumTitle: song.albumTitle,
            duration: song.duration,
            availability: availability,
            inLibrary: song.inLibrary,
            isExplicit: song.isExplicit,
            hasImage: song.hasImage
        )
    }
}

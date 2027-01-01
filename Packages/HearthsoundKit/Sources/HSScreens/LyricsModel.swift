// SPDX-License-Identifier: MPL-2.0
// LyricsModel: the current song's lyrics, read ahead for the next song and remembered for a while.
import Foundation
import HSModel
import HSRestAPI

/// The lyrics of the current song: loading, the lyrics or none, and the last failure.
@MainActor
@Observable
package final class LyricsModel {
    /// What is shown for the current song.
    package enum State: Equatable {
        /// The lyrics are being read.
        case loading
        /// The song's lyrics.
        case lyrics(Lyrics)
        /// The server has no lyrics for the song.
        case none
        /// Reading the lyrics failed.
        case failed(HSError)
    }

    /// How many answers are remembered.
    private static let cacheLimit = 20

    /// One lyrics request, shared by every waiter until it finishes.
    private struct PendingRequest {
        /// The request's sequence number, so an old request never clears a newer one.
        let sequence: Int
        /// The task resolving to the lyrics (nil for none) or the error.
        let task: Task<Result<Lyrics?, HSError>, Never>
    }

    /// What is remembered for one song.
    private enum Cached {
        /// The song's lyrics.
        case lyrics(Lyrics)
        /// The server has no lyrics for the song.
        case none

        /// The state the answer shows.
        var state: State {
            switch self {
            case .lyrics(let lyrics):
                return .lyrics(lyrics)
            case .none:
                return .none
            }
        }
    }

    /// The state for the current song.
    package private(set) var state: State = .loading

    private var rest: RestClient
    private var currentID: String?
    private var aheadID: String?
    private var cache: [String: Cached] = [:]
    private var rememberOrder: [String] = []
    private var requests: [String: PendingRequest] = [:]
    private var requestSequence = 0
    private var displayTask: Task<Void, Never>?
    private var aheadTask: Task<Void, Never>?

    /// Called when the server rejects the API key.
    package var onUnauthorized: (() -> Void)?
    /// Reads the lyrics answer stored for a download, shown when reading from the server fails.
    package var stored: ((String) async -> StoredLyrics?)?

    /// Creates the model.
    ///
    /// - Parameter rest: The REST client that reads the lyrics.
    package init(rest: RestClient) {
        self.rest = rest
    }

    /// Replaces the REST client after the account's API key changes.
    ///
    /// - Parameter rest: The client carrying the new key.
    package func updateRest(_ rest: RestClient) {
        self.rest = rest
    }

    /// Shows the lyrics of the song that plays now and reads the next song's ahead of time.
    ///
    /// - Parameters:
    ///   - current: The current song's client id, or nil when nothing plays.
    ///   - ahead: The next song's client id, when one is known.
    package func moved(current: String?, ahead: String?) {
        let previous = currentID
        currentID = current
        aheadID = ahead
        if let current {
            if current != previous {
                start(current)
            }
            loadAhead(ahead, excluding: current)
        } else {
            displayTask?.cancel()
            displayTask = nil
            state = .loading
            loadAhead(ahead, excluding: nil)
        }
    }

    /// Reads the current song's lyrics again.
    package func retry() {
        guard let id = currentID else { return }
        start(id)
    }

    /// Reads the current song's lyrics again after the event stream reconnected, when reading failed.
    package func reconnected() {
        guard case .failed = state, let id = currentID else { return }
        start(id)
    }

    /// Forgets one song's answer because its stored file changed, and reads the current song again.
    ///
    /// What is shown stays until the new answer arrives, and an older request that is still
    /// running is not shared or kept.
    ///
    /// - Parameter id: The song's client id.
    package func forget(songID id: String) {
        cache[id] = nil
        rememberOrder.removeAll { $0 == id }
        requests[id] = nil
        if currentID == id {
            let request = requestLyrics(for: id)
            displayTask?.cancel()
            displayTask = Task { [weak self] in
                let result = await request.value
                guard let self, !Task.isCancelled, self.currentID == id else { return }
                self.apply(result, for: id)
            }
        }
        if aheadID == id {
            aheadTask?.cancel()
            aheadTask = nil
            loadAhead(id, excluding: currentID)
        }
    }

    /// Stops reading and forgets every answer, when the account signs out.
    package func stop() {
        displayTask?.cancel()
        displayTask = nil
        aheadTask?.cancel()
        aheadTask = nil
        for request in requests.values {
            request.task.cancel()
        }
        requests.removeAll()
        cache.removeAll()
        rememberOrder.removeAll()
        currentID = nil
        aheadID = nil
        state = .loading
    }

    /// Shows one song's lyrics from the cache, or reads them.
    ///
    /// - Parameter id: The song's client id.
    private func start(_ id: String) {
        displayTask?.cancel()
        if let cached = cache[id] {
            displayTask = nil
            state = cached.state
            return
        }
        state = .loading
        let request = requestLyrics(for: id)
        displayTask = Task { [weak self] in
            let result = await request.value
            guard let self, !Task.isCancelled, self.currentID == id else { return }
            self.apply(result, for: id)
        }
    }

    /// Reads the next song's lyrics in the background, so they are there at once.
    ///
    /// - Parameters:
    ///   - id: The next song's client id, when one is known.
    ///   - current: The current song's client id, skipped when the next song repeats it.
    private func loadAhead(_ id: String?, excluding current: String?) {
        guard let id, id != current, cache[id] == nil else { return }
        let request = requestLyrics(for: id)
        aheadTask?.cancel()
        aheadTask = Task { [weak self] in
            let result = await request.value
            guard let self, !Task.isCancelled else { return }
            if case .success(let lyrics) = result {
                self.remember(lyrics, for: id)
            }
        }
    }

    /// Applies one answer for a song: remembers it, and shows it when the song is still current.
    ///
    /// A failure is never remembered; a refused key opens Sign In.
    ///
    /// - Parameters:
    ///   - result: The answer.
    ///   - id: The song the answer is for.
    private func apply(_ result: Result<Lyrics?, HSError>, for id: String) {
        switch result {
        case .success(let lyrics):
            remember(lyrics, for: id)
            guard currentID == id else { return }
            state = lyrics.map(State.lyrics) ?? .none
        case .failure(let error):
            if error == .unauthorized {
                onUnauthorized?()
            }
            guard currentID == id else { return }
            // Lyrics already on screen stay when reading them again fails.
            if case .lyrics = state { return }
            state = .failed(error)
        }
    }

    /// The request for one song's lyrics, shared by everyone waiting for it.
    ///
    /// - Parameter id: The song's client id.
    /// - Returns: A task resolving to the lyrics (nil for none) or the error.
    private func requestLyrics(for id: String) -> Task<Result<Lyrics?, HSError>, Never> {
        if let existing = requests[id] {
            return existing.task
        }
        requestSequence += 1
        let sequence = requestSequence
        let rest = self.rest
        let stored = self.stored
        let task = Task { [weak self] in
            let result: Result<Lyrics?, HSError>
            do {
                result = .success(try await rest.lyrics(id: id))
            } catch let error as HSError {
                if let stored, let answer = await stored(id) {
                    result = .success(answer.lyrics)
                } else {
                    result = .failure(error)
                }
            } catch {
                result = .failure(.server(status: 0))
            }
            if let self, self.requests[id]?.sequence == sequence {
                self.requests[id] = nil
            }
            return result
        }
        requests[id] = PendingRequest(sequence: sequence, task: task)
        return task
    }

    /// Remembers one answer, keeping the newest twenty.
    ///
    /// - Parameters:
    ///   - lyrics: The lyrics, or nil when the song has none.
    ///   - id: The song's client id.
    private func remember(_ lyrics: Lyrics?, for id: String) {
        if cache[id] == nil, rememberOrder.count >= Self.cacheLimit {
            let oldest = rememberOrder.removeFirst()
            cache[oldest] = nil
        }
        rememberOrder.removeAll { $0 == id }
        rememberOrder.append(id)
        cache[id] = lyrics.map(Cached.lyrics) ?? Cached.none
    }
}

// SPDX-License-Identifier: MPL-2.0
// StationFeeder: asks the server for station songs and hands them to the player; it never touches the queue.
import Foundation
import HSNativeAPI
import HSModel

/// Requests station songs from the server for the playback controller.
///
/// The feeder only makes requests. The playback controller owns the queue,
/// the station session and every decision about what plays.
@MainActor
package final class StationFeeder {
    /// How many station entries ahead of the current one trigger a refill.
    package static let lookahead = 5
    /// How many songs one refill asks for.
    package static let batchSize = 10
    /// How many queue songs Autoplay builds its station from.
    package static let autoplaySeedCount = 25
    /// How many queue ids a request excludes at most.
    package static let exclusionLimit = 1000
    /// How many extra batches are asked for when a batch holds no playable song.
    package static let batchAttempts = 3

    private var native: NativeAPI
    private var task: Task<Void, Never>?
    private var generation = 0
    private var running = false

    /// Creates a feeder for the current server connection.
    ///
    /// - Parameter native: The native API client. The controller updates it
    ///   when the connection changes.
    package init(native: NativeAPI) {
        self.native = native
    }

    /// Whether a start or refill is in flight.
    package var isRunning: Bool { running }

    /// Replaces the API client after the connection changes.
    ///
    /// - Parameter native: The client for the new connection.
    package func update(native: NativeAPI) {
        self.native = native
    }

    /// Cancels the request in flight and frees the slot. A cancelled request
    /// never calls its completion.
    package func cancel() {
        task?.cancel()
        task = nil
        running = false
        generation += 1
    }

    /// Starts a station and returns its session with playable songs.
    ///
    /// Songs this account cannot play are dropped. When none is left, up to
    /// `batchAttempts` more batches are asked for; when still none is left,
    /// the request fails with `HSError.invalid`.
    ///
    /// - Parameters:
    ///   - seed: The station seed, or the queue Autoplay builds from.
    ///   - excluding: Song ids the station must not serve.
    ///   - isPlayable: Whether a served song can be played right now.
    /// - Returns: The station session and its playable songs.
    /// - Throws: `HSError` when the request fails.
    package func station(
        for seed: RadioSeed,
        excluding: [String],
        isPlayable: @escaping @MainActor (Song) -> Bool
    ) async throws -> StartedStation {
        let started = try await native.startRadio(seed, excluding: excluding)
        var songs = started.songs.filter(isPlayable)
        var attempts = 0
        while songs.isEmpty, attempts < Self.batchAttempts {
            attempts += 1
            let next = try await native.nextRadioSongs(
                session: started.session.id,
                count: Self.batchSize,
                excluding: excluding
            )
            if next.isEmpty { break }
            songs = next.filter(isPlayable)
        }
        guard !songs.isEmpty else { throw HSError.invalid(detail: nil) }
        return StartedStation(session: started.session, songs: songs)
    }

    /// Asks for the next batch of a station.
    ///
    /// One request at a time: a call while one runs is ignored. An empty
    /// answer means the station ran out.
    ///
    /// - Parameters:
    ///   - session: The station session id.
    ///   - excluding: Song ids the station must not serve.
    ///   - isPlayable: Whether a served song can be played right now.
    ///   - completion: Receives the playable songs, or the request's error.
    package func refill(
        session: String,
        excluding: [String],
        isPlayable: @escaping @MainActor (Song) -> Bool,
        completion: @escaping @MainActor (Result<[Song], HSError>) -> Void
    ) {
        guard !running else { return }
        running = true
        let expected = generation
        task = Task { [weak self] in
            guard let self else { return }
            let result: Result<[Song], HSError>
            do {
                let songs = try await self.batch(
                    session: session,
                    excluding: excluding,
                    isPlayable: isPlayable
                )
                result = .success(songs)
            } catch let error as HSError {
                result = .failure(error)
            } catch {
                result = .failure(.unreachable)
            }
            guard !Task.isCancelled, self.generation == expected else { return }
            self.running = false
            self.task = nil
            completion(result)
        }
    }

    /// Starts a station for Autoplay through the same one-at-a-time slot as `refill`.
    ///
    /// - Parameters:
    ///   - seed: The queue songs to build the station from.
    ///   - excluding: Song ids the station must not serve.
    ///   - isPlayable: Whether a served song can be played right now.
    ///   - completion: Receives the started station, or the request's error.
    package func start(
        _ seed: RadioSeed,
        excluding: [String],
        isPlayable: @escaping @MainActor (Song) -> Bool,
        completion: @escaping @MainActor (Result<StartedStation, HSError>) -> Void
    ) {
        guard !running else { return }
        running = true
        let expected = generation
        task = Task { [weak self] in
            guard let self else { return }
            let result: Result<StartedStation, HSError>
            do {
                let started = try await self.station(
                    for: seed,
                    excluding: excluding,
                    isPlayable: isPlayable
                )
                result = .success(started)
            } catch let error as HSError {
                result = .failure(error)
            } catch {
                result = .failure(.unreachable)
            }
            guard !Task.isCancelled, self.generation == expected else { return }
            self.running = false
            self.task = nil
            completion(result)
        }
    }

    /// Asks for one batch and keeps asking while the batches hold no playable song.
    ///
    /// - Parameters:
    ///   - session: The station session id.
    ///   - excluding: Song ids the station must not serve.
    ///   - isPlayable: Whether a served song can be played right now.
    /// - Returns: The playable songs of the batch, or an empty list when the station ran out.
    private func batch(
        session: String,
        excluding: [String],
        isPlayable: @MainActor (Song) -> Bool
    ) async throws -> [Song] {
        var songs = try await native.nextRadioSongs(
            session: session,
            count: Self.batchSize,
            excluding: excluding
        )
        var playable = songs.filter(isPlayable)
        var attempts = 0
        while playable.isEmpty, !songs.isEmpty, attempts < Self.batchAttempts {
            attempts += 1
            songs = try await native.nextRadioSongs(
                session: session,
                count: Self.batchSize,
                excluding: excluding
            )
            playable = songs.filter(isPlayable)
        }
        return playable
    }
}

// SPDX-License-Identifier: MPL-2.0
// QueueKeeper: keeps the playing queue and its position, on the phone and on the server, so playback resumes later.
import Foundation
import HSModel
import HSRestAPI
import HSStore
import HSTransport

/// The queue as it is kept between runs: the songs in play order, the shuffle order it replaced, and where playback was.
package struct StoredQueue: Codable, Sendable, Equatable {
    /// The songs in play order, at most 1000.
    package var songs: [Song]
    /// The play-order positions in the order shuffle replaced, when shuffle was on.
    package var unshuffled: [Int]?
    /// The index of the current song in `songs`.
    package var currentIndex: Int
    /// The station the queue belonged to, when it was a station.
    package var station: StationSession?
    /// The indices of station entries in `songs`, relative to the kept list.
    package var stationIndices: [Int]?
    /// The indices of station entries that had begun playing, relative to the kept list.
    package var revealedIndices: [Int]?

    /// Creates a stored queue.
    ///
    /// - Parameters:
    ///   - songs: The songs in play order.
    ///   - unshuffled: The play-order positions in shuffle order, or nil.
    ///   - currentIndex: The index of the current song.
    ///   - station: The station the queue belonged to, when any.
    ///   - stationIndices: The indices of station entries in the kept list.
    ///   - revealedIndices: The indices of station entries that had begun playing.
    package init(
        songs: [Song],
        unshuffled: [Int]?,
        currentIndex: Int,
        station: StationSession? = nil,
        stationIndices: [Int]? = nil,
        revealedIndices: [Int]? = nil
    ) {
        self.songs = songs
        self.unshuffled = unshuffled
        self.currentIndex = currentIndex
        self.station = station
        self.stationIndices = stationIndices
        self.revealedIndices = revealedIndices
    }
}

/// How far into the current song playback was.
package struct StoredQueuePosition: Codable, Sendable, Equatable {
    /// The index of the song in the stored queue.
    package var index: Int
    /// The song's client id, so a different song at that place never takes the position.
    package var songID: String
    /// The position in seconds.
    package var seconds: TimeInterval

    /// Creates a stored position.
    ///
    /// - Parameters:
    ///   - index: The index of the song in the stored queue.
    ///   - songID: The song's client id.
    ///   - seconds: The position in seconds.
    package init(index: Int, songID: String, seconds: TimeInterval) {
        self.index = index
        self.songID = songID
        self.seconds = seconds
    }
}

/// Keeps the playing queue and its position on the phone, and the queue on the server for the other devices.
///
/// The queue is written on the phone on every queue or song change, and its position every five seconds of playing,
/// on a pause, on a seek and when the app enters the background. The server is sent the queue two seconds after
/// the last change, and at once when the app enters the background with a change waiting; a failed send is ignored,
/// because the next change sends the whole queue again. An empty queue is never sent, because that would delete the
/// saved one, and an unchanged queue is never sent, because the server keeps whichever device wrote last.
@MainActor
package final class QueueKeeper {
    /// The setting key holding the queue.
    package static let queueKey = "queue"
    /// The setting key holding the position.
    package static let positionKey = "queuePosition"
    /// How long a change waits before the queue is sent to the server.
    private static let sendDelay: TimeInterval = 2
    /// How far playback moves before the stored position is rewritten.
    private static let positionStep: TimeInterval = 5

    private let library: LibraryStore
    private var rest: RestClient
    private let clock: any HSTiming
    private var stopped = false
    /// The queue last recorded, for the server.
    private var queue: StoredQueue?
    /// The position last reported, for the next write and the server.
    private var position: StoredQueuePosition?
    /// The position last written to the phone, for the five-second step.
    private var writtenSeconds: TimeInterval = -1
    /// Whether something changed since the last successful send, or since the keeper was filled.
    private var pending = false
    /// Counts changes, so a send that finishes after a newer change leaves that change pending.
    private var generation = 0
    private var queueTask: Task<Void, Never>?
    private var positionTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?

    /// Creates a keeper for one player.
    ///
    /// - Parameters:
    ///   - library: The library store holding the settings.
    ///   - rest: The REST client for the server's saved queue.
    ///   - clock: The clock for the send delay.
    package init(library: LibraryStore, rest: RestClient, clock: any HSTiming = SystemTiming()) {
        self.library = library
        self.rest = rest
        self.clock = clock
    }

    /// Replaces the REST client after the account's API key changed.
    ///
    /// - Parameter rest: The connection carrying the new key.
    package func updateRest(_ rest: RestClient) {
        self.rest = rest
    }

    /// The queue last saved on the phone, when it can be restored.
    ///
    /// - Parameter library: The library store.
    /// - Returns: The stored queue, or nil when there is none, it cannot be read, or its current index is out of range.
    package static func storedQueue(in library: LibraryStore) -> StoredQueue? {
        guard let stored = library.setting(StoredQueue.self, key: queueKey),
              !stored.songs.isEmpty,
              stored.songs.indices.contains(stored.currentIndex)
        else { return nil }
        return stored
    }

    /// The position last saved on the phone.
    ///
    /// - Parameter library: The library store.
    /// - Returns: The stored position, or nil when there is none or it cannot be read.
    package static func storedPosition(in library: LibraryStore) -> StoredQueuePosition? {
        library.setting(StoredQueuePosition.self, key: positionKey)
    }

    /// Records the queue and the position restored at launch, writing both on the phone without sending them.
    ///
    /// - Parameters:
    ///   - queue: The restored queue.
    ///   - position: The restored position within the current song.
    package func restored(_ queue: StoredQueue, position: StoredQueuePosition) {
        guard !stopped else { return }
        self.queue = queue
        self.position = position
        writePosition(force: true)
        writeQueue()
    }

    /// Records a queue change at the given playback position: writes both on the phone now and sends the queue
    /// to the server after a pause.
    ///
    /// - Parameters:
    ///   - queue: The queue as it is now.
    ///   - seconds: The playback position in the current song now, in seconds.
    package func queueChanged(_ queue: StoredQueue, seconds: TimeInterval) {
        guard !stopped else { return }
        self.queue = queue
        let index = queue.currentIndex
        let songID = queue.songs.indices.contains(index) ? queue.songs[index].id : ""
        position = StoredQueuePosition(index: index, songID: songID, seconds: max(0, seconds))
        writePosition(force: true)
        writeQueue()
        markPending()
        scheduleSend()
    }

    /// Records a song changed in place, such as a like, writes the queue on the phone and sends nothing.
    ///
    /// - Parameter queue: The queue with its songs as they are now.
    package func songsChanged(_ queue: StoredQueue) {
        guard !stopped else { return }
        self.queue = queue
        writeQueue()
    }

    /// Records the playback position.
    ///
    /// The position is written on the phone when `force` is true or it moved five seconds since the last write.
    /// A pause and a stop also send the queue to the server.
    ///
    /// - Parameters:
    ///   - position: The position reported now.
    ///   - force: Whether to write the position even when it moved less than five seconds.
    ///   - sendQueue: Whether to send the queue to the server as well.
    package func positionChanged(_ position: StoredQueuePosition, force: Bool, sendQueue: Bool = false) {
        guard !stopped else { return }
        if position != self.position {
            markPending()
        }
        self.position = position
        writePosition(force: force)
        if sendQueue {
            markPending()
            scheduleSend()
        }
    }

    /// Writes any waiting change on the phone and sends the queue to the server at once, when a change is waiting.
    ///
    /// Called when the app enters the background, which may freeze or stop the app before a pending write runs.
    /// Nothing is sent when nothing changed since the last send or the restore.
    package func flush() {
        guard !stopped, pending else { return }
        writeQueue()
        writePosition(force: true)
        sendTask?.cancel()
        sendTask = Task { [weak self] in
            await self?.send()
        }
    }

    /// Writes the latest queue and position on the phone, waits for both writes, then stops the keeper for good.
    ///
    /// For closing a session when switching accounts: the next session on this account reads what was written.
    package func finish() async {
        writeQueue()
        writePosition(force: true)
        await queueTask?.value
        await positionTask?.value
        stop()
    }

    /// Stops the keeper for good, dropping pending writes, for sign-out.
    package func stop() {
        stopped = true
        queueTask?.cancel()
        positionTask?.cancel()
        sendTask?.cancel()
        sendTask = nil
    }

    /// Writes the queue to the phone, chained after the previous write.
    private func writeQueue() {
        guard let queue else { return }
        let library = self.library
        let previous = queueTask
        queueTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await library.setSetting(queue, key: Self.queueKey)
        }
    }

    /// Writes the position to the phone when asked or when it moved five seconds, chained after the previous write.
    ///
    /// - Parameter force: Whether to write it even when it moved less.
    /// - Returns: True when a write was started.
    @discardableResult
    private func writePosition(force: Bool) -> Bool {
        guard let position else { return false }
        guard force || abs(position.seconds - writtenSeconds) >= Self.positionStep else { return false }
        writtenSeconds = position.seconds
        let library = self.library
        let previous = positionTask
        positionTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await library.setSetting(position, key: Self.positionKey)
        }
        return true
    }

    /// Marks a change waiting to be sent to the server.
    private func markPending() {
        pending = true
        generation += 1
    }

    /// Sends the queue to the server two seconds after the last change.
    private func scheduleSend() {
        sendTask?.cancel()
        sendTask = Task { [weak self, clock] in
            do {
                try await clock.sleep(for: Self.sendDelay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.send()
        }
    }

    /// Sends the queue and its position to the server; nothing is sent for an empty or unchanged queue, and a
    /// failure is ignored.
    private func send() async {
        guard !Task.isCancelled, !stopped, pending, let queue,
              queue.songs.indices.contains(queue.currentIndex) else { return }
        let current = queue.songs[queue.currentIndex]
        let seconds: TimeInterval
        if let position, position.index == queue.currentIndex, position.songID == current.id {
            seconds = max(0, position.seconds)
        } else {
            seconds = 0
        }
        let ids = queue.songs.map(\.id)
        let sending = generation
        do {
            try await rest.savePlayQueueByIndex(ids: ids, currentIndex: queue.currentIndex, position: seconds)
            if generation == sending {
                pending = false
            }
        } catch {
            // Ignored: the next change sends the whole queue again.
        }
    }
}

// SPDX-License-Identifier: MPL-2.0
// AcquisitionService: asks the server to acquire a song and follows it until playable or failed.
import Foundation
import HSEvents
import HSModel
import HSRestAPI
import HSTransport

/// The acquisition flow of one song: the only caller of `hsAcquire`.
///
/// It asks the server for the song, follows acquisition events and a lost-event
/// resync, and retries temporary failures with the delays of the web player.
@MainActor
package final class AcquisitionService {
    /// Whether the song is playable from its stored file or a growing stream.
    package enum Mode: Sendable, Equatable {
        /// The stored file is complete.
        case stored
        /// A growing stream is playable while the acquisition continues.
        case growing
    }

    /// Where the flow is.
    package enum Status: Sendable, Equatable {
        /// No request is active.
        case idle
        /// The server is acquiring the song.
        case waiting(Acquisition)
        /// The song is playable.
        case ready(songID: String, mode: Mode)
        /// The server rejected the API key while acquiring.
        case unauthorized(songID: String)
        /// The acquisition failed for good.
        case failed(songID: String, reason: FailureReason?, detail: String?)
    }

    /// Whether this build can ask the server to acquire songs.
    package static var isAvailable: Bool {
        #if ON_DEMAND
        return true
        #else
        return false
        #endif
    }

    /// Called whenever the status changes.
    package var onChange: ((Status) -> Void)?
    /// Called when the server rejects the API key during an acquisition call.
    package var onUnauthorized: (() -> Void)?
    /// Called with an abandoned acquisition id and its song id.
    package var onAbandoned: ((String, String) -> Void)?

    /// The current flow status.
    package private(set) var status: Status = .idle {
        didSet {
            if oldValue != status {
                onChange?(status)
            }
        }
    }

    private var rest: RestClient
    private let clock: any HSTiming
    private let log: HSLog
    private var generation = 0
    private var attempts = 0
    private var requestedID: String?
    private var tracked: (acquisitionID: String, songID: String)?
    private var requestTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var resyncTask: Task<Void, Never>?

    /// Creates an acquisition service.
    ///
    /// - Parameters:
    ///   - rest: The REST client that calls `hsAcquire` and `hsGetAvailability`.
    ///   - clock: The clock for retry delays.
    ///   - log: The log for internal notes.
    package init(rest: RestClient, clock: any HSTiming, log: HSLog = .live) {
        self.rest = rest
        self.clock = clock
        self.log = log
    }

    /// Replaces the REST client after the account's API key changes.
    ///
    /// - Parameter rest: The client carrying the new key.
    package func updateRest(_ rest: RestClient) {
        self.rest = rest
    }

    /// Starts following a song, resetting the retry count.
    ///
    /// - Parameters:
    ///   - id: The song's client id.
    ///   - retry: Whether to ignore the song's cooldown.
    package func request(id: String, retry: Bool = false) {
        guard Self.isAvailable else {
            generation += 1
            cancelTasks()
            requestedID = id
            status = .failed(songID: id, reason: .permissionDenied, detail: nil)
            return
        }
        attempts = 0
        ask(id: id, retry: retry)
    }

    /// Ends the flow and drops late answers.
    package func clear() {
        generation += 1
        attempts = 0
        requestedID = nil
        tracked = nil
        cancelTasks()
        status = .idle
    }

    /// Leaves the flow, reporting any active acquisition so the caller can abandon it.
    package func leave() {
        if let tracked {
            onAbandoned?(tracked.acquisitionID, tracked.songID)
        }
        generation += 1
        attempts = 0
        requestedID = nil
        tracked = nil
        retryTask?.cancel()
        retryTask = nil
        resyncTask?.cancel()
        resyncTask = nil
        status = .idle
    }

    /// Applies a server event to the waiting flow.
    ///
    /// - Parameter event: The event to apply.
    package func apply(_ event: ServerEvent) {
        switch event {
        case .acquisitionUpdated(let updated):
            if let active = tracked, updated.id == active.acquisitionID, updated.state.isTerminal {
                tracked = nil
            }
            guard case .waiting(let current) = status else { return }
            let matches: Bool
            if current.id.isEmpty {
                matches = updated.targetID == (requestedID ?? current.targetID)
            } else {
                matches = updated.id == current.id
            }
            guard matches else { return }
            if updated.state == .completed {
                if let id = requestedID {
                    tracked = nil
                    status = .ready(songID: id, mode: .stored)
                }
                return
            }
            if updated.state == .failed || updated.state == .cancelled {
                let reason = updated.failureReason
                    ?? (updated.state == .cancelled ? FailureReason.cancelled : nil)
                fail(
                    id: requestedID ?? updated.targetID,
                    reason: reason,
                    detail: updated.failureDetail
                )
                return
            }
            if !updated.id.isEmpty {
                tracked = (updated.id, requestedID ?? updated.targetID)
            }
            if updated.progressive || updated.fastStart {
                if let id = requestedID {
                    status = .ready(songID: id, mode: .growing)
                }
                return
            }
            status = .waiting(updated)
        case .trackAvailability(let songID, let availability):
            if availability.isStored {
                if tracked?.songID == songID {
                    tracked = nil
                }
                if case .waiting = status, songID == requestedID {
                    status = .ready(songID: songID, mode: .stored)
                }
            }
        default:
            break
        }
    }

    /// Replaces the waiting state with what the server reports now.
    package func resync() {
        guard retryTask == nil, case .waiting = status, let id = requestedID else { return }
        resyncTask?.cancel()
        let currentGeneration = generation
        resyncTask = Task { [weak self] in
            guard let self else { return }
            let entries: [AvailabilityEntry]
            do {
                entries = try await self.rest.availability(ids: [id])
            } catch let error as HSError {
                if error == .unauthorized {
                    self.onUnauthorized?()
                }
                return
            } catch {
                return
            }
            guard self.generation == currentGeneration, case .waiting = self.status else {
                return
            }
            if let entry = entries.first(where: { $0.id == id }) ?? entries.first {
                if entry.state.isStored {
                    if self.tracked?.songID == id {
                        self.tracked = nil
                    }
                    self.status = .ready(songID: id, mode: .stored)
                    return
                }
                if let acquisitionID = entry.acquisitionID, !acquisitionID.isEmpty {
                    self.tracked = (acquisitionID, id)
                }
                if entry.progressive || entry.fastStart {
                    self.status = .ready(songID: id, mode: .growing)
                    return
                }
                if let acquisitionID = entry.acquisitionID, !acquisitionID.isEmpty {
                    if case .waiting(let current) = self.status, current.id.isEmpty {
                        self.status = .waiting(Acquisition(
                            id: acquisitionID,
                            targetID: current.targetID,
                            state: current.state,
                            percent: entry.percent,
                            awaitingSource: entry.awaitingSource,
                            parkReason: entry.parkReason,
                            fastStart: entry.fastStart,
                            progressive: entry.progressive,
                            failureReason: nil,
                            failureDetail: nil
                        ))
                    }
                    return
                }
            }
            self.fail(id: id, reason: nil, detail: nil)
        }
    }

    /// Sends an acquire request and applies its row.
    private func ask(id: String, retry: Bool) {
        cancelRetry()
        requestTask?.cancel()
        resyncTask?.cancel()
        resyncTask = nil
        generation += 1
        let currentGeneration = generation
        requestedID = id
        status = .waiting(Acquisition(id: "", targetID: id, state: .searching))
        requestTask = Task { [weak self] in
            guard let self else { return }
            do {
                let row = try await self.rest.acquire(id: id, priority: .play, retry: retry)
                guard self.generation == currentGeneration, case .waiting = self.status else {
                    if self.requestedID != id, let row, !row.id.isEmpty, !row.state.isTerminal {
                        self.onAbandoned?(row.id, id)
                    }
                    return
                }
                guard let row else {
                    self.resync()
                    return
                }
                self.apply(row: row)
            } catch let error as HSError {
                guard self.generation == currentGeneration, case .waiting = self.status else {
                    return
                }
                if error == .unauthorized {
                    self.onUnauthorized?()
                    self.status = .unauthorized(songID: id)
                    return
                }
                self.fail(id: id, reason: Self.reason(from: error), detail: nil)
            } catch {
                guard self.generation == currentGeneration, case .waiting = self.status else {
                    return
                }
                self.fail(id: id, reason: .backendUnavailable, detail: nil)
            }
        }
    }

    /// Applies one row of the acquire answer.
    private func apply(row: Acquisition) {
        guard case .waiting = status else { return }
        let id = requestedID ?? row.targetID
        if row.state == .failed || row.state == .cancelled {
            let reason = row.failureReason
                ?? (row.state == .cancelled ? FailureReason.cancelled : nil)
            fail(id: id, reason: reason, detail: row.failureDetail)
            return
        }
        if row.state == .completed {
            tracked = nil
            status = .ready(songID: id, mode: .stored)
            return
        }
        if !row.id.isEmpty {
            tracked = (row.id, id)
        }
        if row.progressive || row.fastStart {
            status = .ready(songID: id, mode: .growing)
            return
        }
        status = .waiting(row)
    }

    /// Fails the flow, scheduling an automatic retry first when one is due.
    private func fail(id: String, reason: FailureReason?, detail: String?) {
        guard retryTask == nil else { return }
        if scheduleRetry(id: id, reason: reason) {
            return
        }
        if tracked?.songID == id {
            tracked = nil
        }
        status = .failed(songID: id, reason: reason, detail: detail)
    }

    /// Schedules the next automatic retry, keeping the flow waiting.
    private func scheduleRetry(id: String, reason: FailureReason?) -> Bool {
        let delays = Self.retryDelays(for: reason)
        guard attempts < delays.count else { return false }
        let delay = delays[attempts]
        attempts += 1
        let currentGeneration = generation
        retryTask?.cancel()
        status = .waiting(Acquisition(id: "", targetID: id, state: .searching))
        retryTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: delay)
            } catch {
                return
            }
            guard self.generation == currentGeneration,
                  case .waiting = self.status,
                  self.requestedID == id
            else { return }
            self.retryTask = nil
            self.ask(id: id, retry: true)
        }
        return true
    }

    /// Cancels the pending retry timer.
    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    /// Cancels every in-flight task.
    private func cancelTasks() {
        requestTask?.cancel()
        requestTask = nil
        retryTask?.cancel()
        retryTask = nil
        resyncTask?.cancel()
        resyncTask = nil
    }

    /// The retry delays for a failure reason.
    private static func retryDelays(for reason: FailureReason?) -> [TimeInterval] {
        guard let reason else { return [0.5, 2.0] }
        if reason == .backendUnavailable { return [0.5, 2.0] }
        if reason == .timeout || reason == .allCandidatesFailed || reason == .verificationFailed {
            return [0.5]
        }
        return []
    }

    /// Maps an acquire error to a failure reason.
    private static func reason(from error: HSError) -> FailureReason? {
        switch error {
        case .forbidden(let reason):
            if let reason, !reason.isEmpty {
                return FailureReason(rawValue: reason)
            }
            return .permissionDenied
        case .notFound, .invalid, .server, .decoding:
            return nil
        default:
            return .backendUnavailable
        }
    }
}

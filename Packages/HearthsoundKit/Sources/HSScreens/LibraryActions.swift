// SPDX-License-Identifier: MPL-2.0
// LibraryActions: optimistic like, dislike, rating and library writes.
import Foundation
import HSModel
import HSRestAPI
import HSTransport
import Observation

/// Optimistic likes, dislikes, ratings and library membership writes.
///
/// Each change reaches `onChange` at once and is then sent to the server.
/// Requests for one id run one after another. A failed write that no newer
/// change has replaced restores the last confirmed values and reports the
/// failure for five seconds.
@MainActor
@Observable
package final class LibraryActions {
    /// What kind of write failed, for the message shown where it was made.
    package enum Failure: Equatable, Hashable, Sendable {
        /// A like or dislike.
        case like
        /// A rating.
        case rating
        /// A library membership change.
        case library
    }

    /// How long a failure message stays up.
    package static let failureDuration: TimeInterval = 5

    /// The latest failure message per entity id.
    package private(set) var failures: [String: Failure] = [:]
    /// Called with every optimistic change and with a restore after failure.
    package var onChange: ((EntityChange) -> Void)?
    /// Called when a request is rejected as unauthorized.
    package var onUnauthorized: (() -> Void)?

    private struct EntityState {
        var confirmedFeedback: Feedback?
        var confirmedLibrary: Bool?
        var desiredFeedback: Feedback?
        var desiredLibrary: Bool?
        var token = 0
        var queued: Task<Void, Never>?
    }

    private var rest: RestClient
    private let clock: any HSTiming
    private var states: [String: EntityState] = [:]
    private var failureTasks: [String: Task<Void, Never>] = [:]

    /// Creates the actions over a REST client and clock.
    ///
    /// - Parameters:
    ///   - rest: The REST client sending the writes.
    ///   - clock: The clock spacing the five-second failure messages.
    package init(rest: RestClient, clock: any HSTiming = SystemTiming()) {
        self.rest = rest
        self.clock = clock
    }

    /// Replaces the REST client after a key change.
    ///
    /// - Parameter rest: The new REST client.
    package func update(rest: RestClient) {
        self.rest = rest
    }

    /// Toggles the like of one entity, clearing a dislike when it is set.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - feedback: The feedback the screen shows before the tap.
    package func toggleLike(id: String, feedback: Feedback) {
        let current = states[id]?.desiredFeedback ?? feedback
        let liked = !current.isLiked
        let target = Feedback(
            isLiked: liked,
            isDisliked: liked ? false : current.isDisliked,
            rating: current.rating
        )
        let value: FeedbackValue
        if liked {
            value = .like
        } else if target.isDisliked {
            value = .dislike
        } else {
            value = .none
        }
        submit(
            id: id,
            currentFeedback: feedback,
            currentLibrary: nil,
            optimistic: EntityChange(id: id, feedback: target),
            targetFeedback: target,
            targetLibrary: nil,
            failure: .like
        ) { rest in
            try await rest.setFeedback(id: id, value: value)
        }
    }

    /// Toggles the dislike of one entity, clearing a like when it is set.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - feedback: The feedback the screen shows before the tap.
    package func toggleDislike(id: String, feedback: Feedback) {
        let current = states[id]?.desiredFeedback ?? feedback
        let disliked = !current.isDisliked
        let target = Feedback(
            isLiked: disliked ? false : current.isLiked,
            isDisliked: disliked,
            rating: current.rating
        )
        let value: FeedbackValue
        if disliked {
            value = .dislike
        } else if target.isLiked {
            value = .like
        } else {
            value = .none
        }
        submit(
            id: id,
            currentFeedback: feedback,
            currentLibrary: nil,
            optimistic: EntityChange(id: id, feedback: target),
            targetFeedback: target,
            targetLibrary: nil,
            failure: .like
        ) { rest in
            try await rest.setFeedback(id: id, value: value)
        }
    }

    /// Sets one entity's rating, or clears it with zero.
    ///
    /// - Parameters:
    ///   - rating: The rating from 0 to 5.
    ///   - id: The entity's client id.
    ///   - feedback: The feedback the screen shows before the change.
    package func setRating(_ rating: Int, id: String, feedback: Feedback) {
        let bounded = max(0, min(5, rating))
        let target = (states[id]?.desiredFeedback ?? feedback).with(rating: bounded)
        submit(
            id: id,
            currentFeedback: feedback,
            currentLibrary: nil,
            optimistic: EntityChange(id: id, feedback: target),
            targetFeedback: target,
            targetLibrary: nil,
            failure: .rating
        ) { rest in
            try await rest.setRating(bounded, id: id)
        }
    }

    /// Adds one entity to the library or removes it.
    ///
    /// - Parameters:
    ///   - inLibrary: Whether the entity should be in the library.
    ///   - id: The entity's client id.
    ///   - current: Whether the library holds the entity before the change.
    package func setInLibrary(_ inLibrary: Bool, id: String, current: Bool) {
        submit(
            id: id,
            currentFeedback: nil,
            currentLibrary: current,
            optimistic: EntityChange(id: id, inLibrary: inLibrary),
            targetFeedback: nil,
            targetLibrary: inLibrary,
            failure: .library
        ) { rest in
            try await rest.setInLibrary(inLibrary, id: id)
        }
    }

    /// Publishes an optimistic change and queues its write after earlier
    /// writes for the same id.
    private func submit(
        id: String,
        currentFeedback: Feedback?,
        currentLibrary: Bool?,
        optimistic: EntityChange,
        targetFeedback: Feedback?,
        targetLibrary: Bool?,
        failure: Failure,
        write: @escaping @Sendable (RestClient) async throws -> Void
    ) {
        var state = states[id] ?? EntityState()
        if state.confirmedFeedback == nil, let currentFeedback {
            state.confirmedFeedback = currentFeedback
        }
        if state.confirmedLibrary == nil, let currentLibrary {
            state.confirmedLibrary = currentLibrary
        }
        if let feedback = optimistic.feedback {
            state.desiredFeedback = feedback
        }
        if let inLibrary = optimistic.inLibrary {
            state.desiredLibrary = inLibrary
        }
        state.token += 1
        let token = state.token
        let previous = state.queued
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            do {
                try await write(self.rest)
                self.finish(
                    id: id,
                    token: token,
                    targetFeedback: targetFeedback,
                    targetLibrary: targetLibrary
                )
            } catch {
                self.fail(
                    id: id,
                    token: token,
                    error: error,
                    failure: failure
                )
            }
        }
        state.queued = task
        states[id] = state
        onChange?(optimistic)
    }

    /// Records a confirmed write.
    private func finish(
        id: String,
        token: Int,
        targetFeedback: Feedback?,
        targetLibrary: Bool?
    ) {
        guard var state = states[id] else { return }
        if let targetFeedback {
            state.confirmedFeedback = targetFeedback
        }
        if let targetLibrary {
            state.confirmedLibrary = targetLibrary
        }
        states[id] = state
        if failures[id] != nil {
            failures[id] = nil
            failureTasks[id]?.cancel()
            failureTasks[id] = nil
        }
        if state.token == token {
            states[id]?.queued = nil
        }
    }

    /// Records a failed write: a newest write restores the last confirmed
    /// values and shows the failure for five seconds; an older one waits for
    /// the newer write.
    private func fail(
        id: String,
        token: Int,
        error: any Error,
        failure: Failure
    ) {
        if (error as? HSError) == .unauthorized {
            onUnauthorized?()
        }
        guard var state = states[id], state.token == token else { return }
        state.queued = nil
        state.desiredFeedback = state.confirmedFeedback
        state.desiredLibrary = state.confirmedLibrary
        states[id] = state
        onChange?(EntityChange(
            id: id,
            feedback: state.confirmedFeedback,
            inLibrary: state.confirmedLibrary
        ))
        failures[id] = failure
        failureTasks[id]?.cancel()
        let clock = self.clock
        failureTasks[id] = Task { @MainActor [weak self] in
            do {
                try await clock.sleep(for: Self.failureDuration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.failures[id] == failure {
                self.failures[id] = nil
            }
            self.failureTasks[id] = nil
        }
    }
}

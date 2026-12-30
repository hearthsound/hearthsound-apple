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
/// write of the same kind has replaced restores the last confirmed value and
/// reports the failure for five seconds. Confirmed values are kept only while
/// a write for the id is pending, so a later change starts from what the
/// screen shows.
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
    /// How long after a write finishes an entity's state is still not settled.
    package static let settleWindow: TimeInterval = 5

    /// The latest failure message per entity id.
    package private(set) var failures: [String: Failure] = [:]
    /// Called with every optimistic change and with a restore after failure.
    package var onChange: ((EntityChange) -> Void)?
    /// Called when a request is rejected as unauthorized.
    package var onUnauthorized: (() -> Void)?

    /// The like or dislike part of a feedback value.
    private enum LikeChoice: Equatable {
        case liked
        case disliked
        case none

        /// Reads the choice a feedback value holds.
        ///
        /// - Parameter feedback: The feedback to read.
        init(_ feedback: Feedback) {
            if feedback.isLiked {
                self = .liked
            } else if feedback.isDisliked {
                self = .disliked
            } else {
                self = .none
            }
        }

        /// Whether the choice is a like.
        var isLiked: Bool { self == .liked }
        /// Whether the choice is a dislike.
        var isDisliked: Bool { self == .disliked }

        /// The value the feedback endpoint takes for this choice.
        var value: FeedbackValue {
            switch self {
            case .liked: return .like
            case .disliked: return .dislike
            case .none: return .none
            }
        }
    }

    /// Which kind of write a failed request was.
    private enum Aspect {
        case like
        case rating
        case library
    }

    /// The confirmed and pending values of one entity while writes run.
    private struct EntityState {
        /// The feedback the server last confirmed.
        var confirmedFeedback: Feedback?
        /// The library membership the server last confirmed.
        var confirmedLibrary: Bool?
        /// The like the newest like write is sending, while one is pending.
        var desiredLike: LikeChoice?
        /// The rating the newest rating write is sending, while one is pending.
        var desiredRating: Int?
        /// The membership the newest library write is sending, while one is pending.
        var desiredLibrary: Bool?
        /// The number of the newest like write.
        var likeToken = 0
        /// The number of the newest rating write.
        var ratingToken = 0
        /// The number of the newest library write.
        var libraryToken = 0
        /// The last write queued for the entity.
        var tail: Task<Void, Never>?

        /// Whether any write for the entity has not answered yet.
        var hasPending: Bool {
            desiredLike != nil || desiredRating != nil || desiredLibrary != nil
        }
    }

    /// The feedback a caller passed to the last write for one entity, and the
    /// feedback that write showed.
    ///
    /// A screen that has not refreshed, such as an open long-press menu, keeps
    /// passing its old feedback after the write has finished. While the same
    /// value keeps arriving, the actions build on the shown value instead.
    private struct RememberedFeedback {
        /// The feedback the caller passed.
        var passed: Feedback
        /// The feedback the last write showed.
        var shown: Feedback
    }

    private var rest: RestClient
    private let clock: any HSTiming
    private var states: [String: EntityState] = [:]
    private var remembered: [String: RememberedFeedback] = [:]
    private var failureTasks: [String: Task<Void, Never>] = [:]
    private var finishedAt: [String: TimeInterval] = [:]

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

    /// Whether an entity's writes are quiet: none is pending and none finished in the last five seconds.
    ///
    /// A lookup that started before a fresh like would otherwise undo it, so
    /// the read copy is applied only while this holds.
    ///
    /// - Parameter id: The entity's client id.
    /// - Returns: True when a server lookup may overwrite the shown state.
    package func isSettled(_ id: String) -> Bool {
        if states[id]?.hasPending == true { return false }
        guard let finished = finishedAt[id] else { return true }
        return clock.currentSeconds - finished >= Self.settleWindow
    }

    /// Records that a write for one entity finished now and prunes old entries.
    ///
    /// - Parameter id: The entity's client id.
    private func noteFinished(_ id: String) {
        let now = clock.currentSeconds
        finishedAt[id] = now
        for (key, time) in finishedAt where now - time >= Self.settleWindow {
            finishedAt.removeValue(forKey: key)
        }
    }

    /// Toggles the like of one entity, clearing a dislike when it is set.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - feedback: The feedback the screen shows before the tap.
    package func toggleLike(id: String, feedback: Feedback) {
        let base = baseFeedback(id: id, feedback: feedback)
        var state = states[id] ?? EntityState()
        if state.confirmedFeedback == nil {
            state.confirmedFeedback = base
        }
        let current = state.desiredLike ?? LikeChoice(base)
        let target: LikeChoice = current == .liked ? .none : .liked
        let shown = Feedback(
            isLiked: target.isLiked,
            isDisliked: target.isDisliked,
            rating: state.desiredRating ?? base.rating
        )
        state.desiredLike = target
        state.likeToken += 1
        let token = state.likeToken
        let previous = state.tail
        state.tail = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            do {
                try await self.rest.setFeedback(id: id, value: target.value)
                self.finish(id: id, token: token, failure: .like, like: target)
            } catch {
                self.fail(id: id, token: token, error: error, failure: .like, aspect: .like)
            }
        }
        states[id] = state
        remember(id: id, passed: feedback, shown: shown)
        onChange?(EntityChange(id: id, feedback: shown))
    }

    /// Toggles the dislike of one entity, clearing a like when it is set.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - feedback: The feedback the screen shows before the tap.
    package func toggleDislike(id: String, feedback: Feedback) {
        let base = baseFeedback(id: id, feedback: feedback)
        var state = states[id] ?? EntityState()
        if state.confirmedFeedback == nil {
            state.confirmedFeedback = base
        }
        let current = state.desiredLike ?? LikeChoice(base)
        let target: LikeChoice = current == .disliked ? .none : .disliked
        let shown = Feedback(
            isLiked: target.isLiked,
            isDisliked: target.isDisliked,
            rating: state.desiredRating ?? base.rating
        )
        state.desiredLike = target
        state.likeToken += 1
        let token = state.likeToken
        let previous = state.tail
        state.tail = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            do {
                try await self.rest.setFeedback(id: id, value: target.value)
                self.finish(id: id, token: token, failure: .like, like: target)
            } catch {
                self.fail(id: id, token: token, error: error, failure: .like, aspect: .like)
            }
        }
        states[id] = state
        remember(id: id, passed: feedback, shown: shown)
        onChange?(EntityChange(id: id, feedback: shown))
    }

    /// Sets one entity's rating, or clears it with zero.
    ///
    /// - Parameters:
    ///   - rating: The rating from 0 to 5.
    ///   - id: The entity's client id.
    ///   - feedback: The feedback the screen shows before the change.
    package func setRating(_ rating: Int, id: String, feedback: Feedback) {
        let bounded = max(0, min(5, rating))
        let base = baseFeedback(id: id, feedback: feedback)
        var state = states[id] ?? EntityState()
        if state.confirmedFeedback == nil {
            state.confirmedFeedback = base
        }
        let like = state.desiredLike ?? LikeChoice(base)
        let shown = Feedback(isLiked: like.isLiked, isDisliked: like.isDisliked, rating: bounded)
        state.desiredRating = bounded
        state.ratingToken += 1
        let token = state.ratingToken
        let previous = state.tail
        state.tail = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            do {
                try await self.rest.setRating(bounded, id: id)
                self.finish(id: id, token: token, failure: .rating, rating: bounded)
            } catch {
                self.fail(id: id, token: token, error: error, failure: .rating, aspect: .rating)
            }
        }
        states[id] = state
        remember(id: id, passed: feedback, shown: shown)
        onChange?(EntityChange(id: id, feedback: shown))
    }

    /// Rates one entity from a tapped star, clearing the rating when the star is
    /// the one the entity shows.
    ///
    /// - Parameters:
    ///   - star: The tapped star, from 1 to 5.
    ///   - id: The entity's client id.
    ///   - feedback: The feedback the screen shows before the tap.
    package func rate(_ star: Int, id: String, feedback: Feedback) {
        let current = states[id]?.desiredRating ?? baseFeedback(id: id, feedback: feedback).rating
        setRating(star == current ? 0 : star, id: id, feedback: feedback)
    }

    /// Adds one entity to the library or removes it.
    ///
    /// - Parameters:
    ///   - inLibrary: Whether the entity should be in the library.
    ///   - id: The entity's client id.
    ///   - current: Whether the library holds the entity before the change.
    package func setInLibrary(_ inLibrary: Bool, id: String, current: Bool) {
        var state = states[id] ?? EntityState()
        if state.confirmedLibrary == nil {
            state.confirmedLibrary = current
        }
        state.desiredLibrary = inLibrary
        state.libraryToken += 1
        let token = state.libraryToken
        let previous = state.tail
        state.tail = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            do {
                try await self.rest.setInLibrary(inLibrary, id: id)
                self.finish(id: id, token: token, failure: .library, library: inLibrary)
            } catch {
                self.fail(id: id, token: token, error: error, failure: .library, aspect: .library)
            }
        }
        states[id] = state
        onChange?(EntityChange(id: id, inLibrary: inLibrary))
    }

    /// Records a confirmed write and drops the entity's state once nothing is
    /// pending.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - token: The write's token for its kind.
    ///   - failure: The failure kind this write would clear.
    ///   - like: The like or dislike the write confirmed, for a feedback write.
    ///   - rating: The rating the write confirmed, for a rating write.
    ///   - library: The membership the write confirmed, for a library write.
    private func finish(
        id: String,
        token: Int,
        failure: Failure,
        like: LikeChoice? = nil,
        rating: Int? = nil,
        library: Bool? = nil
    ) {
        guard var state = states[id] else { return }
        if let like {
            state.confirmedFeedback = Self.confirmedFeedback(state).with(
                liked: like.isLiked,
                disliked: like.isDisliked
            )
            if state.likeToken == token {
                state.desiredLike = nil
            }
        }
        if let rating {
            state.confirmedFeedback = Self.confirmedFeedback(state).with(rating: rating)
            if state.ratingToken == token {
                state.desiredRating = nil
            }
        }
        if let library {
            state.confirmedLibrary = library
            if state.libraryToken == token {
                state.desiredLibrary = nil
            }
        }
        states[id] = state.hasPending ? state : nil
        noteFinished(id)
        if let shown = Self.shownFeedback(state) {
            updateRememberedShown(id: id, shown: shown)
        }
        if failures[id] == failure {
            failures[id] = nil
            failureTasks[id]?.cancel()
            failureTasks[id] = nil
        }
    }

    /// Records a failed write: the newest write for its kind restores the last
    /// confirmed value and reports the failure for five seconds; an older one
    /// waits for the newer write.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - token: The failed write's token for its kind.
    ///   - error: The error the write threw.
    ///   - failure: The failure kind to report.
    ///   - aspect: The kind of value the write changed.
    private func fail(
        id: String,
        token: Int,
        error: any Error,
        failure: Failure,
        aspect: Aspect
    ) {
        if (error as? HSError) == .unauthorized {
            onUnauthorized?()
        }
        guard var state = states[id] else { return }
        switch aspect {
        case .like:
            guard state.likeToken == token else { return }
            state.desiredLike = nil
        case .rating:
            guard state.ratingToken == token else { return }
            state.desiredRating = nil
        case .library:
            guard state.libraryToken == token else { return }
            state.desiredLibrary = nil
        }
        states[id] = state.hasPending ? state : nil
        noteFinished(id)
        switch aspect {
        case .like, .rating:
            if let shown = Self.shownFeedback(state) {
                updateRememberedShown(id: id, shown: shown)
                onChange?(EntityChange(id: id, feedback: shown))
            }
        case .library:
            if let library = state.confirmedLibrary {
                onChange?(EntityChange(id: id, inLibrary: library))
            }
        }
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

    /// The feedback a new write builds on.
    ///
    /// While the caller passes the same feedback it passed to the previous
    /// write, it is a screen that has not refreshed, such as an open long-press
    /// menu, so the value that write showed is used. A different value means
    /// the screen has refreshed, and that value is trusted.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - feedback: The feedback the caller passes.
    /// - Returns: The feedback to build on.
    private func baseFeedback(id: String, feedback: Feedback) -> Feedback {
        guard let record = remembered[id], record.passed == feedback, record.shown != feedback else {
            return feedback
        }
        return record.shown
    }

    /// Remembers what a write was given and showed for one entity.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - feedback: The feedback the caller passed.
    ///   - shown: The feedback the write showed.
    private func remember(id: String, passed feedback: Feedback, shown: Feedback) {
        remembered[id] = RememberedFeedback(passed: feedback, shown: shown)
    }

    /// Updates the shown value of an entity's remembered feedback, keeping what
    /// the caller passed.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - shown: The feedback now shown.
    private func updateRememberedShown(id: String, shown: Feedback) {
        guard var record = remembered[id] else { return }
        record.shown = shown
        remembered[id] = record
    }

    /// The feedback a state shows: confirmed values under any pending change.
    ///
    /// - Parameter state: The entity's state.
    /// - Returns: The feedback to show, or nil when none was confirmed.
    private static func shownFeedback(_ state: EntityState) -> Feedback? {
        guard var feedback = state.confirmedFeedback else { return nil }
        if let like = state.desiredLike {
            feedback = feedback.with(liked: like.isLiked, disliked: like.isDisliked)
        }
        if let rating = state.desiredRating {
            feedback = feedback.with(rating: rating)
        }
        return feedback
    }

    /// The confirmed feedback of a state, empty when none was seen.
    ///
    /// - Parameter state: The entity's state.
    /// - Returns: The confirmed feedback.
    private static func confirmedFeedback(_ state: EntityState) -> Feedback {
        state.confirmedFeedback ?? Feedback()
    }
}

// SPDX-License-Identifier: MPL-2.0
// LibraryActions: optimistic like, dislike, rating and library writes.
import Foundation
import HSModel
import HSRestAPI
import HSStore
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

    /// Called after the server confirmed a change, to mark it sent and remove the row when
    /// running reads have ended.
    package var markConfirmed: ((String, String, Int64) async -> Void)?
    /// Called when a change is refused for good, to remove its pending row.
    package var discardPending: ((String, String, Int64) async -> Void)?

    private var rest: RestClient
    private let store: LibraryStore?
    private let clock: any HSTiming
    private var states: [String: EntityState] = [:]
    private var sendTasks: [String: Task<Void, Never>] = [:]
    private var failureTasks: [String: Task<Void, Never>] = [:]
    private var finishedAt: [String: TimeInterval] = [:]

    /// Creates the actions over a REST client, a store and a clock.
    ///
    /// Pending rows saved before a restart restore the shown values and keep `isSettled` false.
    ///
    /// - Parameters:
    ///   - rest: The REST client sending the writes.
    ///   - store: The library store holding pending offline changes, when there is one.
    ///   - clock: The clock spacing the five-second failure messages.
    package init(rest: RestClient, store: LibraryStore? = nil, clock: any HSTiming = SystemTiming()) {
        self.rest = rest
        self.store = store
        self.clock = clock
        restorePending()
    }

    /// Restores the shown states from the pending rows saved before a restart.
    private func restorePending() {
        guard let store, let rows = try? store.pendingChanges() else { return }
        for row in rows where !row.isSent {
            var state = states[row.entityID] ?? EntityState()
            switch row.aspect {
            case "like":
                if let previous = row.previous {
                    state.confirmedFeedback = (state.confirmedFeedback ?? Feedback()).with(
                        liked: previous == "like",
                        disliked: previous == "dislike"
                    )
                }
                state.desiredLike = Self.likeChoice(row.value)
            case "rating":
                if let previous = row.previous, let rating = Int(previous) {
                    state.confirmedFeedback = (state.confirmedFeedback ?? Feedback()).with(rating: rating)
                }
                state.desiredRating = Int(row.value)
            case "library":
                if state.confirmedLibrary == nil {
                    state.confirmedLibrary = row.previous == "1"
                }
                state.desiredLibrary = row.value == "1"
            default:
                continue
            }
            states[row.entityID] = state
        }
    }

    /// Replaces the REST client after a key change.
    ///
    /// - Parameter rest: The new REST client.
    package func update(rest: RestClient) {
        self.rest = rest
    }

    /// Whether a write for an entity has not answered yet.
    ///
    /// - Parameter id: The entity's client id.
    /// - Returns: True from the tap until the server confirmed or refused the newest change.
    package func hasPendingWrite(_ id: String) -> Bool {
        states[id]?.hasPending == true
    }

    /// Whether an entity's writes are quiet: none is pending and none finished in the last five seconds.
    ///
    /// A lookup that started before a fresh like would otherwise undo it, so
    /// the read copy is applied only while this holds.
    ///
    /// - Parameter id: The entity's client id.
    /// - Returns: True when a server lookup may overwrite the shown state.
    package func isSettled(_ id: String) -> Bool {
        if hasPendingWrite(id) { return false }
        guard let finished = finishedAt[id] else { return true }
        return clock.currentSeconds - finished >= Self.settleWindow
    }

    /// The entities a server list may not overwrite: a write is pending or one finished in the last five seconds.
    package var unsettledIDs: Set<String> {
        let now = clock.currentSeconds
        var ids = Set(states.lazy.filter { $0.value.hasPending }.map(\.key))
        for (id, time) in finishedAt where now - time < Self.settleWindow {
            ids.insert(id)
        }
        return ids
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
        let base = feedback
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
        let changedAt = Self.milliseconds(Date())
        let previousValue = Self.likeString(LikeChoice(state.confirmedFeedback ?? base))
        let previous = state.tail
        state.tail = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.sendTasks[id]?.value
            await self.savePending(
                id: id,
                aspect: "like",
                value: target.value.rawValue,
                previous: previousValue,
                changedAt: changedAt
            )
            do {
                try await self.rest.setFeedback(id: id, value: target.value)
                await self.finish(
                    id: id,
                    token: token,
                    failure: .like,
                    aspect: "like",
                    changedAt: changedAt,
                    like: target
                )
            } catch {
                await self.fail(
                    id: id,
                    token: token,
                    error: error,
                    failure: .like,
                    aspect: .like,
                    changedAt: changedAt
                )
            }
        }
        states[id] = state
        onChange?(EntityChange(id: id, feedback: shown))
    }

    /// Toggles the dislike of one entity, clearing a like when it is set.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - feedback: The feedback the screen shows before the tap.
    package func toggleDislike(id: String, feedback: Feedback) {
        let base = feedback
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
        let changedAt = Self.milliseconds(Date())
        let previousValue = Self.likeString(LikeChoice(state.confirmedFeedback ?? base))
        let previous = state.tail
        state.tail = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.sendTasks[id]?.value
            await self.savePending(
                id: id,
                aspect: "like",
                value: target.value.rawValue,
                previous: previousValue,
                changedAt: changedAt
            )
            do {
                try await self.rest.setFeedback(id: id, value: target.value)
                await self.finish(
                    id: id,
                    token: token,
                    failure: .like,
                    aspect: "like",
                    changedAt: changedAt,
                    like: target
                )
            } catch {
                await self.fail(
                    id: id,
                    token: token,
                    error: error,
                    failure: .like,
                    aspect: .like,
                    changedAt: changedAt
                )
            }
        }
        states[id] = state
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
        let base = feedback
        var state = states[id] ?? EntityState()
        if state.confirmedFeedback == nil {
            state.confirmedFeedback = base
        }
        let like = state.desiredLike ?? LikeChoice(base)
        let shown = Feedback(isLiked: like.isLiked, isDisliked: like.isDisliked, rating: bounded)
        state.desiredRating = bounded
        state.ratingToken += 1
        let token = state.ratingToken
        let changedAt = Self.milliseconds(Date())
        let previousValue = String(state.confirmedFeedback?.rating ?? base.rating)
        let previous = state.tail
        state.tail = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.sendTasks[id]?.value
            await self.savePending(
                id: id,
                aspect: "rating",
                value: String(bounded),
                previous: previousValue,
                changedAt: changedAt
            )
            do {
                try await self.rest.setRating(bounded, id: id)
                await self.finish(
                    id: id,
                    token: token,
                    failure: .rating,
                    aspect: "rating",
                    changedAt: changedAt,
                    rating: bounded
                )
            } catch {
                await self.fail(
                    id: id,
                    token: token,
                    error: error,
                    failure: .rating,
                    aspect: .rating,
                    changedAt: changedAt
                )
            }
        }
        states[id] = state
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
        let current = states[id]?.desiredRating ?? feedback.rating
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
        let changedAt = Self.milliseconds(Date())
        let previousValue: String? = state.confirmedLibrary.map { $0 ? "1" : "0" }
        let previous = state.tail
        state.tail = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.sendTasks[id]?.value
            await self.savePending(
                id: id,
                aspect: "library",
                value: inLibrary ? "1" : "0",
                previous: previousValue,
                changedAt: changedAt
            )
            do {
                try await self.rest.setInLibrary(inLibrary, id: id)
                await self.finish(
                    id: id,
                    token: token,
                    failure: .library,
                    aspect: "library",
                    changedAt: changedAt,
                    library: inLibrary
                )
            } catch {
                await self.fail(
                    id: id,
                    token: token,
                    error: error,
                    failure: .library,
                    aspect: .library,
                    changedAt: changedAt
                )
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
        aspect: String,
        changedAt: Int64,
        like: LikeChoice? = nil,
        rating: Int? = nil,
        library: Bool? = nil
    ) async {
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
        if failures[id] == failure {
            failures[id] = nil
            failureTasks[id]?.cancel()
            failureTasks[id] = nil
        }
        await markConfirmed?(id, aspect, changedAt)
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
        aspect: Aspect,
        changedAt: Int64
    ) async {
        if (error as? HSError) == .unauthorized {
            onUnauthorized?()
        }
        if Task.isCancelled {
            return
        }
        if let hsError = error as? HSError, Self.keepable(hsError) || hsError == .cancelled {
            // The row and the shown value wait for the next connection.
            return
        }
        await discardPending?(id, Self.aspectName(aspect), changedAt)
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
    /// The stored word of one aspect.
    ///
    /// - Parameter aspect: The aspect.
    /// - Returns: `like`, `rating` or `library`.
    private static func aspectName(_ aspect: Aspect) -> String {
        switch aspect {
        case .like: return "like"
        case .rating: return "rating"
        case .library: return "library"
        }
    }

    /// Whether a failed write keeps its pending row and shown value for a later try.
    ///
    /// - Parameter error: The error the write threw.
    /// - Returns: True for offline and similar temporary answers.
    private static func keepable(_ error: HSError) -> Bool {
        switch error {
        case .offline, .unreachable, .unavailable, .rateLimited, .unauthorized:
            return true
        default:
            return false
        }
    }

    /// The words a like choice is stored in.
    ///
    /// - Parameter choice: The chosen like or dislike.
    /// - Returns: `like`, `dislike` or `none`.
    private static func likeString(_ choice: LikeChoice) -> String {
        switch choice {
        case .liked: return "like"
        case .disliked: return "dislike"
        case .none: return "none"
        }
    }

    /// The like choice stored in words.
    ///
    /// - Parameter raw: The stored word.
    /// - Returns: The choice.
    private static func likeChoice(_ raw: String) -> LikeChoice {
        switch raw {
        case "like": return .liked
        case "dislike": return .disliked
        default: return .none
        }
    }

    /// The current time in unix milliseconds.
    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// Saves one pending change before its request is sent.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - aspect: The changed aspect.
    ///   - value: The wanted value.
    ///   - previous: The confirmed value before the change.
    ///   - changedAt: When the change was made, in unix milliseconds.
    private func savePending(
        id: String,
        aspect: String,
        value: String,
        previous: String?,
        changedAt: Int64
    ) async {
        guard let store else { return }
        try? await store.savePending(PendingChange(
            entityID: id,
            aspect: aspect,
            value: value,
            previous: previous,
            changedAt: changedAt
        ))
    }

    /// Stores the newest wanted value of every entity with an unsent change, then cancels the queued writes, for closing the session.
    ///
    /// A second quick change is stored even when the first is still being sent, so the last choice waits
    /// on disk for the next session of this account instead of being lost.
    package func close() async {
        let now = Self.milliseconds(Date())
        for (id, state) in states {
            let confirmedLike = LikeChoice(state.confirmedFeedback ?? Feedback())
            if let like = state.desiredLike {
                await savePending(
                    id: id,
                    aspect: "like",
                    value: like.value.rawValue,
                    previous: Self.likeString(confirmedLike),
                    changedAt: now
                )
            }
            if let rating = state.desiredRating {
                await savePending(
                    id: id,
                    aspect: "rating",
                    value: String(rating),
                    previous: String(state.confirmedFeedback?.rating ?? 0),
                    changedAt: now
                )
            }
            if let library = state.desiredLibrary {
                await savePending(
                    id: id,
                    aspect: "library",
                    value: library ? "1" : "0",
                    previous: state.confirmedLibrary.map { $0 ? "1" : "0" },
                    changedAt: now
                )
            }
        }
        for task in sendTasks.values {
            task.cancel()
        }
        sendTasks = [:]
        for state in states.values {
            state.tail?.cancel()
        }
        for task in failureTasks.values {
            task.cancel()
        }
        failureTasks = [:]
    }

    /// Sends every waiting change oldest first, one at a time.
    ///
    /// Stops at a keepable error; a definite refusal drops the row and restores the shown value.
    ///
    /// - Parameter timeout: How long to try before stopping, in seconds; nil tries to the end.
    package func sendPending(timeout: TimeInterval? = nil) async {
        guard let timeout else {
            await runPending()
            return
        }
        let work = Task { @MainActor [weak self] in await self?.runPending() }
        let timer = Task { [clock] in
            try? await clock.sleep(for: timeout)
            work.cancel()
        }
        await work.value
        timer.cancel()
    }

    /// Sends the pending rows one by one.
    private func runPending() async {
        guard let store, let rows = try? store.pendingChanges() else { return }
        for row in rows {
            guard !Task.isCancelled else { return }
            guard let current = (try? store.pendingChanges())?.first(where: {
                $0.entityID == row.entityID && $0.aspect == row.aspect
            }), !current.isSent else { continue }
            let previousSend = sendTasks[current.entityID]
            let entity = current.entityID
            let task: Task<Bool, Never> = Task { @MainActor [weak self] in
                _ = await previousSend?.value
                guard let self, !Task.isCancelled else { return false }
                do {
                    switch current.aspect {
                    case "like":
                        try await self.rest.setFeedback(
                            id: current.entityID,
                            value: FeedbackValue(rawValue: current.value) ?? .none
                        )
                    case "rating":
                        try await self.rest.setRating(Int(current.value) ?? 0, id: current.entityID)
                    case "library":
                        try await self.rest.setInLibrary(current.value == "1", id: current.entityID)
                    default:
                        return true
                    }
                    self.confirm(current)
                    await self.markConfirmed?(current.entityID, current.aspect, current.changedAt)
                    return true
                } catch let error as HSError {
                    if Task.isCancelled || Self.keepable(error) || error == .cancelled {
                        return false
                    }
                    await self.discard(current)
                    return true
                } catch {
                    if Task.isCancelled { return false }
                    await self.discard(current)
                    return true
                }
            }
            sendTasks[entity] = Task { _ = await task.value }
            let keepGoing = await task.value
            if !keepGoing { return }
        }
    }

    /// Records that a pending row reached the server and updates the entity's state.
    ///
    /// - Parameter row: The sent row.
    private func confirm(_ row: PendingChange) {
        guard var state = states[row.entityID] else { return }
        switch row.aspect {
        case "like":
            let choice = Self.likeChoice(row.value)
            if let confirmed = state.confirmedFeedback {
                state.confirmedFeedback = confirmed.with(
                    liked: choice.isLiked,
                    disliked: choice.isDisliked
                )
            }
            if state.desiredLike == choice { state.desiredLike = nil }
        case "rating":
            let rating = Int(row.value) ?? 0
            if let confirmed = state.confirmedFeedback {
                state.confirmedFeedback = confirmed.with(rating: rating)
            }
            if state.desiredRating == rating { state.desiredRating = nil }
        case "library":
            let flag = row.value == "1"
            state.confirmedLibrary = flag
            if state.desiredLibrary == flag { state.desiredLibrary = nil }
        default:
            return
        }
        states[row.entityID] = state.hasPending ? state : nil
        noteFinished(row.entityID)
    }

    /// Drops a refused row and restores the last confirmed value on screen.
    ///
    /// - Parameter row: The refused row.
    private func discard(_ row: PendingChange) async {
        await discardPending?(row.entityID, row.aspect, row.changedAt)
        guard var state = states[row.entityID] else { return }
        switch row.aspect {
        case "like":
            if let desired = state.desiredLike, Self.likeString(desired) == row.value {
                state.desiredLike = nil
            }
        case "rating":
            if state.desiredRating == Int(row.value) {
                state.desiredRating = nil
            }
        case "library":
            if state.desiredLibrary == (row.value == "1") {
                state.desiredLibrary = nil
            }
        default:
            break
        }
        states[row.entityID] = state.hasPending ? state : nil
        noteFinished(row.entityID)
        switch row.aspect {
        case "like", "rating":
            if state.confirmedFeedback != nil, let shown = Self.shownFeedback(state) {
                onChange?(EntityChange(id: row.entityID, feedback: shown))
            }
        case "library":
            if let library = state.confirmedLibrary {
                onChange?(EntityChange(id: row.entityID, inLibrary: library))
            }
        default:
            break
        }
        let failure: Failure
        switch row.aspect {
        case "like": failure = .like
        case "rating": failure = .rating
        default: failure = .library
        }
        failures[row.entityID] = failure
        failureTasks[row.entityID]?.cancel()
        let clock = self.clock
        failureTasks[row.entityID] = Task { @MainActor [weak self] in
            do {
                try await clock.sleep(for: Self.failureDuration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.failures[row.entityID] == failure {
                self.failures[row.entityID] = nil
            }
            self.failureTasks[row.entityID] = nil
        }
    }

    /// The shown value of every entity with a pending change, for search answers.
    package var waitingChanges: [EntityChange] {
        states.keys.compactMap { id in
            guard let state = states[id], state.hasPending else { return nil }
            let feedback: Feedback? = state.desiredLike != nil || state.desiredRating != nil
                ? Self.shownFeedback(state)
                : nil
            return EntityChange(id: id, feedback: feedback, inLibrary: state.desiredLibrary)
        }
    }

}

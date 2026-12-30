// SPDX-License-Identifier: MPL-2.0
// LibraryActionsTests: optimistic writes, confirmed values, failures and restore.
import Foundation
import HSModel
import HSRestAPI
import HSScreens
import HSTestSupport
import HSTransport
import Testing

/// The feedback values of the feedback requests sent so far, in order.
///
/// - Parameter server: The stub server holding the requests.
/// - Returns: The `value` field of each feedback request.
private func feedbackValues(_ server: StubServer) -> [String] {
    server.requests
        .filter { $0.path == "/rest/hsSetFeedback" }
        .compactMap { request in
            request.formValues.first { $0.name == "value" }?.value
        }
}

/// The ratings sent to the rating endpoint so far, in order.
///
/// - Parameter server: The stub server holding the requests.
/// - Returns: The `rating` field of each rating request.
private func ratingValues(_ server: StubServer) -> [String] {
    server.requests
        .filter { $0.path == "/rest/setRating" }
        .compactMap { request in
            request.formValues.first { $0.name == "rating" }?.value
        }
}

/// A failed write answer.
private let failureResponse = json(#"{"error":"no"}"#, status: 500)

@Suite("LibraryActions")
struct LibraryActionsTests {
    /// Builds actions over a harness's stub server and clock.
    ///
    /// - Parameter harness: The running harness.
    /// - Returns: The actions, sending writes to the harness's server.
    @MainActor
    private func makeActions(_ harness: ScreensHarness) -> LibraryActions {
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        return LibraryActions(
            rest: RestClient(connection: connection, http: harness.client),
            clock: harness.clock
        )
    }

    /// A caller that keeps passing the feedback it passed before, as an open
    /// long-press menu does, toggles from the value the finished write showed.
    @MainActor
    @Test func frozenCallerUsesShownValue() async throws {
        let harness = try ScreensHarness { _ in restEnvelope("") }
        defer { harness.shutdown() }
        let actions = makeActions(harness)

        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { feedbackValues(harness.server) == ["like"] }
        try? await Task.sleep(for: .milliseconds(100))

        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { feedbackValues(harness.server) == ["like", "none"] }
        #expect(actions.failures.isEmpty)
    }

    /// A screen that refreshed to a new value is trusted: an external change
    /// the screen shows is not hidden by the finished write.
    @MainActor
    @Test func refreshedScreenValueIsTrusted() async throws {
        let harness = try ScreensHarness { _ in restEnvelope("") }
        defer { harness.shutdown() }
        let actions = makeActions(harness)

        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { feedbackValues(harness.server) == ["like"] }
        try? await Task.sleep(for: .milliseconds(100))

        // The song was disliked elsewhere, so the screen passes a new value.
        actions.toggleLike(id: "tr_1", feedback: Feedback(isDisliked: true))
        await poll { feedbackValues(harness.server) == ["like", "like"] }
        #expect(actions.failures.isEmpty)
    }

    /// Liking from an open menu after a finished rating keeps the shown rating.
    @MainActor
    @Test func likeAfterRatingKeepsShownRating() async throws {
        let harness = try ScreensHarness { _ in restEnvelope("") }
        defer { harness.shutdown() }
        let actions = makeActions(harness)
        let changes = Locked<[EntityChange]>([])
        actions.onChange = { change in
            changes.update { $0.append(change) }
        }

        actions.rate(4, id: "tr_1", feedback: Feedback())
        await poll { ratingValues(harness.server) == ["4"] }
        try? await Task.sleep(for: .milliseconds(100))

        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { feedbackValues(harness.server) == ["like"] }
        #expect(changes.get() == [
            EntityChange(id: "tr_1", feedback: Feedback(rating: 4)),
            EntityChange(id: "tr_1", feedback: Feedback(isLiked: true, rating: 4)),
        ])
    }

    /// Rating twice with the same old feedback follows the rating shown in
    /// between: 3 to 5, then 5 to 3, rather than clearing it as if 3 still showed.
    @MainActor
    @Test func ratingFollowsShownValueWithOldFeedback() async throws {
        let harness = try ScreensHarness { _ in restEnvelope("") }
        defer { harness.shutdown() }
        let actions = makeActions(harness)

        actions.rate(5, id: "tr_1", feedback: Feedback(rating: 3))
        await poll { ratingValues(harness.server) == ["5"] }
        try? await Task.sleep(for: .milliseconds(100))

        actions.rate(3, id: "tr_1", feedback: Feedback(rating: 3))
        await poll { ratingValues(harness.server) == ["5", "3"] }
        try? await Task.sleep(for: .milliseconds(100))

        // Tapping the rating shown now clears it.
        actions.rate(3, id: "tr_1", feedback: Feedback(rating: 3))
        await poll { ratingValues(harness.server) == ["5", "3", "0"] }
        #expect(actions.failures.isEmpty)
    }

    /// A failed rating after a finished one restores the value the finished
    /// write showed, not the old feedback the caller keeps passing.
    @MainActor
    @Test func failedRatingRestoresShownValue() async throws {
        let attempts = Locked(0)
        let harness = try ScreensHarness { request in
            guard request.path == "/rest/setRating" else { return restEnvelope("") }
            let attempt = attempts.update { count -> Int in
                count += 1
                return count
            }
            return attempt == 2 ? failureResponse : restEnvelope("")
        }
        defer { harness.shutdown() }
        let actions = makeActions(harness)
        let changes = Locked<[EntityChange]>([])
        actions.onChange = { change in
            changes.update { $0.append(change) }
        }

        actions.rate(5, id: "tr_1", feedback: Feedback(rating: 3))
        await poll { ratingValues(harness.server) == ["5"] }
        try? await Task.sleep(for: .milliseconds(100))

        actions.rate(4, id: "tr_1", feedback: Feedback(rating: 3))
        await poll { actions.failures["tr_1"] == .rating }
        #expect(changes.get() == [
            EntityChange(id: "tr_1", feedback: Feedback(rating: 5)),
            EntityChange(id: "tr_1", feedback: Feedback(rating: 4)),
            EntityChange(id: "tr_1", feedback: Feedback(rating: 5)),
        ])
    }

    /// A second tap before the first write answers follows the first tap's
    /// optimistic value, and the requests run in order.
    @MainActor
    @Test func queuedTapsSendOrderedValues() async throws {
        let harness = try ScreensHarness { _ in restEnvelope("") }
        defer { harness.shutdown() }
        let actions = makeActions(harness)

        actions.toggleLike(id: "tr_1", feedback: Feedback())
        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { feedbackValues(harness.server) == ["like", "none"] }
        #expect(actions.failures.isEmpty)
    }

    /// A failed like restores the confirmed feedback and keeps its message
    /// until the failure window passes.
    @MainActor
    @Test func failedLikeRestoresAndExpires() async throws {
        let harness = try ScreensHarness { _ in failureResponse }
        defer { harness.shutdown() }
        let actions = makeActions(harness)
        let changes = Locked<[EntityChange]>([])
        actions.onChange = { change in
            changes.update { $0.append(change) }
        }

        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { actions.failures["tr_1"] == .like }
        #expect(changes.get() == [
            EntityChange(id: "tr_1", feedback: Feedback(isLiked: true)),
            EntityChange(id: "tr_1", feedback: Feedback()),
        ])

        await waitForDeadline(harness.clock, after: LibraryActions.failureDuration)
        harness.clock.advance(by: .seconds(LibraryActions.failureDuration))
        await poll { actions.failures["tr_1"] == nil }
    }

    /// A failed like is restored while a queued rating stays optimistic, and
    /// the rating's success does not clear the like's failure.
    @MainActor
    @Test func failedLikeIsNotHiddenByRatingSuccess() async throws {
        let harness = try ScreensHarness { request in
            if request.path == "/rest/hsSetFeedback" {
                return failureResponse
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let actions = makeActions(harness)
        let changes = Locked<[EntityChange]>([])
        actions.onChange = { change in
            changes.update { $0.append(change) }
        }

        actions.toggleLike(id: "tr_1", feedback: Feedback())
        actions.setRating(4, id: "tr_1", feedback: Feedback())
        await poll {
            actions.failures["tr_1"] == .like && harness.server.requests.count == 2
        }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(changes.get() == [
            EntityChange(id: "tr_1", feedback: Feedback(isLiked: true)),
            EntityChange(id: "tr_1", feedback: Feedback(isLiked: true, rating: 4)),
            EntityChange(id: "tr_1", feedback: Feedback(rating: 4)),
        ])
        #expect(actions.failures["tr_1"] == .like)
    }

    /// An older failed write waits for a newer one: the newer success wins and
    /// no restore is published.
    @MainActor
    @Test func olderFailedWriteIsIgnored() async throws {
        let attempts = Locked(0)
        let harness = try ScreensHarness { request in
            guard request.path == "/rest/hsSetFeedback" else { return restEnvelope("") }
            let attempt = attempts.update { count -> Int in
                count += 1
                return count
            }
            return attempt == 1 ? failureResponse : restEnvelope("")
        }
        defer { harness.shutdown() }
        let actions = makeActions(harness)
        let changes = Locked<[EntityChange]>([])
        actions.onChange = { change in
            changes.update { $0.append(change) }
        }

        actions.toggleLike(id: "tr_1", feedback: Feedback())
        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { feedbackValues(harness.server) == ["like", "none"] }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(changes.get() == [
            EntityChange(id: "tr_1", feedback: Feedback(isLiked: true)),
            EntityChange(id: "tr_1", feedback: Feedback()),
        ])
        #expect(actions.failures.isEmpty)
    }

    /// A failed rating restores the confirmed rating under a like.
    @MainActor
    @Test func failedRatingRestoresConfirmedValue() async throws {
        let harness = try ScreensHarness { _ in failureResponse }
        defer { harness.shutdown() }
        let actions = makeActions(harness)
        let changes = Locked<[EntityChange]>([])
        actions.onChange = { change in
            changes.update { $0.append(change) }
        }

        actions.setRating(5, id: "tr_1", feedback: Feedback(isLiked: true, rating: 2))
        await poll { actions.failures["tr_1"] == .rating }
        #expect(changes.get() == [
            EntityChange(id: "tr_1", feedback: Feedback(isLiked: true, rating: 5)),
            EntityChange(id: "tr_1", feedback: Feedback(isLiked: true, rating: 2)),
        ])
    }

    /// A failed library write restores the confirmed membership.
    @MainActor
    @Test func failedLibraryWriteRestoresConfirmedValue() async throws {
        let harness = try ScreensHarness { _ in failureResponse }
        defer { harness.shutdown() }
        let actions = makeActions(harness)
        let changes = Locked<[EntityChange]>([])
        actions.onChange = { change in
            changes.update { $0.append(change) }
        }

        actions.setInLibrary(true, id: "al_1", current: false)
        await poll { actions.failures["al_1"] == .library }
        #expect(changes.get() == [
            EntityChange(id: "al_1", inLibrary: true),
            EntityChange(id: "al_1", inLibrary: false),
        ])
    }
}

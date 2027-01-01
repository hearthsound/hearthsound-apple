// SPDX-License-Identifier: MPL-2.0
// LibraryActionsTests: optimistic writes, confirmed values, failures and restore.
import Foundation
import HSModel
import HSRestAPI
import HSScreens
import HSStore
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

    /// A second tap after the first write finished builds on the feedback the
    /// screen shows after that write.
    @MainActor
    @Test func tapAfterSuccessUsesScreenValue() async throws {
        let harness = try ScreensHarness { _ in restEnvelope("") }
        defer { harness.shutdown() }
        let actions = makeActions(harness)

        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { feedbackValues(harness.server) == ["like"] }
        try? await Task.sleep(for: .milliseconds(100))

        // The like was removed elsewhere, so the screen now shows no opinion.
        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { feedbackValues(harness.server) == ["like", "like"] }
        #expect(actions.failures.isEmpty)
    }

    /// The same star after an outside change rates again instead of clearing
    /// the rating, and tapping the rating the screen shows clears it.
    @MainActor
    @Test func sameStarAfterOutsideChangeRatesAgain() async throws {
        let harness = try ScreensHarness { _ in restEnvelope("") }
        defer { harness.shutdown() }
        let actions = makeActions(harness)

        actions.rate(4, id: "tr_1", feedback: Feedback())
        await poll { ratingValues(harness.server) == ["4"] }
        try? await Task.sleep(for: .milliseconds(100))

        // The rating was cleared elsewhere, so the screen now shows none.
        actions.rate(4, id: "tr_1", feedback: Feedback())
        await poll { ratingValues(harness.server) == ["4", "4"] }
        try? await Task.sleep(for: .milliseconds(100))

        actions.rate(4, id: "tr_1", feedback: Feedback(rating: 4))
        await poll { ratingValues(harness.server) == ["4", "4", "0"] }
        #expect(actions.failures.isEmpty)
    }

    /// An entity counts as unsettled from the tap until five seconds after the
    /// server confirmed it, so no list answer from that time overwrites it.
    @MainActor
    @Test func changedEntityStaysUnsettledForAWhile() async throws {
        let harness = try ScreensHarness { _ in restEnvelope("") }
        defer { harness.shutdown() }
        let actions = makeActions(harness)
        #expect(actions.unsettledIDs.isEmpty)

        actions.rate(4, id: "al_1", feedback: Feedback())
        #expect(actions.unsettledIDs == ["al_1"])
        await poll { ratingValues(harness.server) == ["4"] }
        // The quiet time counts from the moment the write finished, so the clock may only move after that.
        await poll { !actions.hasPendingWrite("al_1") }
        #expect(actions.unsettledIDs == ["al_1"])

        harness.clock.advance(by: .seconds(LibraryActions.settleWindow + 0.5))
        #expect(actions.unsettledIDs.isEmpty)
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
    /// A like then an unlike while offline keeps one row, and the next session sends only the last.
    @MainActor
    @Test func offlineLikeThenUnlikeSendsOnlyTheLast() async throws {
        let harness = try ScreensHarness { _ in restEnvelope("") }
        defer { harness.shutdown() }
        let store = LibraryStore(
            accountID: "account-1",
            supportDirectory: harness.supportDirectory,
            log: HSLog { _, _ in }
        )
        let offline = RestClient(
            connection: ServerConnection(
                address: URL(string: "http://127.0.0.1:9")!,
                apiKey: "k",
                clientName: "hearthsound-ios-test"
            ),
            http: harness.client
        )
        let actions = LibraryActions(rest: offline, store: store, clock: harness.clock)
        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll {
            (try? store.pendingChanges())?.first?.value == "like"
        }
        actions.toggleLike(id: "tr_1", feedback: Feedback(isLiked: true, isDisliked: false, rating: 0))
        await poll {
            (try? store.pendingChanges())?.first?.value == "none"
        }
        try await Task.sleep(for: .milliseconds(100))
        let rows = try store.pendingChanges()
        #expect(rows.count == 1)
        #expect(rows[0].value == "none")
        #expect(rows[0].aspect == "like")
        #expect(actions.failures.isEmpty)
        #expect(!actions.isSettled("tr_1"))

        // A new session restores the waiting row and sends only the last value.
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let restored = LibraryActions(
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )
        restored.markConfirmed = { id, aspect, changedAt in
            try? await store.markSent(entityID: id, aspect: aspect, changedAt: changedAt)
            try? await store.removePending(entityID: id, aspect: aspect, changedAt: changedAt)
        }
        #expect(restored.hasPendingWrite("tr_1"))
        #expect(restored.waitingChanges.contains { $0.id == "tr_1" && $0.feedback?.isLiked == false })
        await restored.sendPending()
        await poll { feedbackValues(harness.server) == ["none"] }
        await poll { (try? store.pendingChanges())?.isEmpty == true }
        #expect(feedbackValues(harness.server) == ["none"])
    }

    /// A refused key keeps the pending like and shows no message.
    @MainActor
    @Test func unauthorizedKeepsPendingLike() async throws {
        let harness = try ScreensHarness { _ in
            json(#"{"subsonic-response":{"status":"failed","error":{"code":40,"message":"Wrong username or password"}}}"#)
        }
        defer { harness.shutdown() }
        let store = LibraryStore(
            accountID: "account-1",
            supportDirectory: harness.supportDirectory,
            log: HSLog { _, _ in }
        )
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let actions = LibraryActions(
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )
        var unauthorized = 0
        actions.onUnauthorized = { unauthorized += 1 }
        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { unauthorized == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(actions.failures.isEmpty)
        #expect(actions.hasPendingWrite("tr_1"))
        #expect((try? store.pendingChanges())?.first?.value == "like")
    }

    /// A like and an unlike while the first write is still on its way: closing stores the unlike, not the like.
    @MainActor
    @Test func closeStoresTheNewestChoiceWhileAWriteIsInFlight() async throws {
        let harness = try ScreensHarness { request in
            if request.path == "/rest/hsSetFeedback" {
                return StubResponse.chunks(
                    [.init(Data("{\"subsonic-response\":{\"status\":\"ok\"}}".utf8), delay: .milliseconds(300))],
                    headers: ["Content-Type": "application/json"]
                )
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let store = LibraryStore(
            accountID: "account-1",
            supportDirectory: harness.supportDirectory,
            log: HSLog { _, _ in }
        )
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let actions = LibraryActions(
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )
        actions.toggleLike(id: "tr_1", feedback: Feedback())
        await poll { feedbackValues(harness.server) == ["like"] }
        actions.toggleLike(id: "tr_1", feedback: Feedback(isLiked: true, isDisliked: false, rating: 0))
        await actions.close()
        store.close()

        // The next session on the same folder restores the last choice and sends it.
        let reopened = LibraryStore(
            accountID: "account-1",
            supportDirectory: harness.supportDirectory,
            log: HSLog { _, _ in }
        )
        defer { reopened.close() }
        let rows = try reopened.pendingChanges()
        #expect(rows.count == 1)
        #expect(rows.first?.aspect == "like")
        #expect(rows.first?.value == "none")
    }

}

// SPDX-License-Identifier: MPL-2.0
// LibraryPartTests: phase order, cancelled refreshes and the 12-poll limit.
import Foundation
import HSModel
import HSScreens
import HSTestSupport
import HSTransport
import Testing

@Suite("LibraryPart")
struct LibraryPartTests {
    /// The stored value and refresh errors resolve to the documented phase
    /// order, and a cancelled refresh changes nothing.
    @MainActor
    @Test func phasesAndErrors() async throws {
        let (stream, continuation) = AsyncStream<String?>.makeStream()
        let clock = ManualClock()
        let result = Locked<HSError?>(.server(status: 500))
        let part = LibraryPart<String>(
            clock: clock,
            stream: { stream },
            refresh: { result.get() }
        )
        if case .loading = part.phase {} else {
            Issue.record("expected loading, got \(part.phase)")
        }

        let task = Task { await part.follow() }
        await poll {
            if case .failed(.server(status: 500)) = part.phase { return true }
            return false
        }

        // A stored value wins over an ordinary error.
        continuation.yield("A")
        await poll {
            if case .content("A") = part.phase { return true }
            return false
        }
        #expect(part.refreshError == .server(status: 500))

        // Not found wins over a stored value.
        result.set(.notFound)
        await part.refresh()
        if case .notFound = part.phase {} else {
            Issue.record("expected notFound, got \(part.phase)")
        }

        // A successful refresh clears the error and shows the value again.
        result.set(nil)
        await part.refresh()
        if case .content("A") = part.phase {} else {
            Issue.record("expected content, got \(part.phase)")
        }
        #expect(part.refreshError == nil)

        // A cancelled refresh is ignored.
        result.set(.cancelled)
        await part.refresh()
        if case .content("A") = part.phase {} else {
            Issue.record("cancelled refresh changed the phase: \(part.phase)")
        }

        task.cancel()
        continuation.finish()
    }

    /// A stored value that vanishes refreshes the part, so a page removed
    /// elsewhere ends in not found instead of waiting forever.
    @MainActor
    @Test func vanishedValueRefreshesToNotFound() async throws {
        let (stream, continuation) = AsyncStream<String?>.makeStream()
        let clock = ManualClock()
        let result = Locked<HSError?>(nil)
        let refreshes = Locked(0)
        let part = LibraryPart<String>(
            clock: clock,
            stream: { stream },
            refresh: {
                refreshes.update { $0 += 1 }
                return result.get()
            }
        )
        let task = Task { await part.follow() }
        continuation.yield("A")
        await poll {
            if case .content("A") = part.phase { return true }
            return false
        }
        await poll { refreshes.get() >= 1 }
        result.set(.notFound)
        continuation.yield(nil)
        await poll {
            if case .notFound = part.phase { return true }
            return false
        }
        #expect(refreshes.get() >= 2)
        task.cancel()
        continuation.finish()
    }

    /// Without a stored value, an ordinary error leaves the failed phase and
    /// a successful refresh leaves loading.
    @MainActor
    @Test func noStoredValuePhases() async {
        let (stream, continuation) = AsyncStream<String?>.makeStream()
        let failed = LibraryPart<String>(
            stream: { stream },
            refresh: { .offline }
        )
        await failed.refresh()
        if case .failed(.offline) = failed.phase {} else {
            Issue.record("expected failed, got \(failed.phase)")
        }

        let loading = LibraryPart<String>(
            stream: { stream },
            refresh: { nil }
        )
        await loading.refresh()
        if case .loading = loading.phase {} else {
            Issue.record("expected loading, got \(loading.phase)")
        }
        continuation.finish()
    }

    /// An incomplete page is refreshed every 10 seconds, at most 12 times.
    @MainActor
    @Test func incompletePagePollsTwelveTimesAtMost() async throws {
        let clock = ManualClock()
        let (stream, continuation) = AsyncStream<String?>.makeStream()
        continuation.yield("partial")
        let refreshes = Locked(0)
        let part = LibraryPart<String>(
            clock: clock,
            isComplete: { _ in false },
            stream: { stream },
            refresh: {
                refreshes.update { $0 += 1 }
                return nil
            }
        )
        let task = Task { await part.follow() }
        defer {
            task.cancel()
            continuation.finish()
        }

        await poll { refreshes.get() == 1 }
        for round in 1...12 {
            await waitForDeadline(clock, after: 10)
            clock.advance(by: .seconds(10))
            await poll { refreshes.get() == 1 + round }
        }
        try? await Task.sleep(for: .milliseconds(40))
        #expect(refreshes.get() == 13)
        #expect(clock.pendingDeadlineSeconds.isEmpty)

        // Advancing time further starts no more refresh.
        clock.advance(by: .seconds(30))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(refreshes.get() == 13)
    }

    /// A complete page is refreshed once and not polled.
    @MainActor
    @Test func completePageDoesNotPoll() async throws {
        let clock = ManualClock()
        let (stream, continuation) = AsyncStream<String?>.makeStream()
        continuation.yield("full")
        let refreshes = Locked(0)
        let part = LibraryPart<String>(
            clock: clock,
            isComplete: { _ in true },
            stream: { stream },
            refresh: {
                refreshes.update { $0 += 1 }
                return nil
            }
        )
        let task = Task { await part.follow() }
        defer {
            task.cancel()
            continuation.finish()
        }
        await poll { refreshes.get() == 1 }
        try? await Task.sleep(for: .milliseconds(40))
        #expect(clock.pendingDeadlineSeconds.isEmpty)
        clock.advance(by: .seconds(30))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(refreshes.get() == 1)
    }

    /// A stored value that changes after the first refresh is still followed.
    @MainActor
    @Test func followsChangesAfterFirstRefresh() async {
        let (stream, continuation) = AsyncStream<String?>.makeStream()
        let refreshes = Locked(0)
        let part = LibraryPart<String>(
            stream: { stream },
            refresh: {
                refreshes.update { $0 += 1 }
                return nil
            }
        )
        let task = Task { await part.follow() }
        defer {
            task.cancel()
            continuation.finish()
        }
        continuation.yield("A")
        await poll {
            if case .content("A") = part.phase { return true }
            return false
        }
        await poll { refreshes.get() == 1 }
        try? await Task.sleep(for: .milliseconds(50))
        continuation.yield("B")
        await poll {
            if case .content("B") = part.phase { return true }
            return false
        }
        #expect(refreshes.get() == 1)
        if case .content(let value) = part.phase {
            #expect(value == "B")
        } else {
            Issue.record("expected B, got \(part.phase)")
        }
        // A stored value that disappears is followed too.
        continuation.yield(nil)
        await poll {
            if case .loading = part.phase { return true }
            return false
        }
    }

    /// Completeness is re-checked after each poll, so a page that fills in
    /// stops the polling early.
    @MainActor
    @Test func pollingStopsWhenPageCompletes() async throws {
        let clock = ManualClock()
        let (stream, continuation) = AsyncStream<String?>.makeStream()
        continuation.yield("partial")
        let complete = Locked(false)
        let refreshes = Locked(0)
        let part = LibraryPart<String>(
            clock: clock,
            isComplete: { _ in complete.get() },
            stream: { stream },
            refresh: {
                refreshes.update { $0 += 1 }
                return nil
            }
        )
        let task = Task { await part.follow() }
        defer {
            task.cancel()
            continuation.finish()
        }
        await poll { refreshes.get() == 1 }
        await waitForDeadline(clock, after: 10)
        complete.set(true)
        clock.advance(by: .seconds(10))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(refreshes.get() == 1)
        #expect(clock.pendingDeadlineSeconds.isEmpty)
    }

    /// A part asked to refresh only on first appear refreshes once across
    /// follows, while a normal part refreshes on every follow.
    @MainActor
    @Test func firstAppearOptionRefreshesOnce() async throws {
        let (stream, continuation) = AsyncStream<String?>.makeStream()
        continuation.yield("full")
        let refreshes = Locked(0)
        let once = LibraryPart<String>(
            refreshOnEveryAppear: false,
            stream: { stream },
            refresh: {
                refreshes.update { $0 += 1 }
                return nil
            }
        )
        let first = Task { await once.follow() }
        await poll { refreshes.get() == 1 }
        first.cancel()
        try? await Task.sleep(for: .milliseconds(40))
        let second = Task { await once.follow() }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(refreshes.get() == 1)
        second.cancel()
        continuation.finish()

        let (everyStream, everyContinuation) = AsyncStream<String?>.makeStream()
        everyContinuation.yield("full")
        let everyRefreshes = Locked(0)
        let every = LibraryPart<String>(
            stream: { everyStream },
            refresh: {
                everyRefreshes.update { $0 += 1 }
                return nil
            }
        )
        let third = Task { await every.follow() }
        await poll { everyRefreshes.get() == 1 }
        third.cancel()
        try? await Task.sleep(for: .milliseconds(40))
        let fourth = Task { await every.follow() }
        await poll { everyRefreshes.get() == 2 }
        fourth.cancel()
        everyContinuation.finish()
    }
}

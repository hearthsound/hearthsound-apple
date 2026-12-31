// SPDX-License-Identifier: MPL-2.0
// LibraryPart: follows one stored library value and refreshes it, re-reading incomplete pages.
import Foundation
import HSModel
import HSTransport
import Observation

/// One screen's observed library value and the refresh that fills it.
///
/// A screen follows its part while it is shown: the part consumes the stored
/// value stream, refreshes once, and re-reads a page the server reported
/// incomplete every 10 seconds, at most 12 times. A list that draws a new
/// random result on every refresh can ask to refresh only the first time it is
/// followed.
@MainActor
@Observable
package final class LibraryPart<Value: Sendable> {
    /// What the screen currently shows.
    package enum Phase {
        /// No value was stored yet and no refresh failed.
        case loading
        /// The stored value.
        case content(Value)
        /// The server answered that the item does not exist.
        case notFound
        /// The last refresh failed with any other error.
        case failed(HSError)
    }

    /// The phase derived from the latest stored value and refresh error.
    package var phase: Phase {
        if error == .notFound { return .notFound }
        if let latest { return .content(latest) }
        if let error { return .failed(error) }
        return .loading
    }

    /// The error of the last refresh, or nil when the last one succeeded.
    ///
    /// A content phase keeps showing the stored value while this is set, so a
    /// screen can refresh again when the connection returns.
    package var refreshError: HSError? {
        error
    }

    private let clock: any HSTiming
    private let isComplete: (Value) -> Bool
    private let refreshOnEveryAppear: Bool
    private let updates: @MainActor () -> AsyncStream<Value?>
    private let performRefresh: @MainActor () async -> HSError?
    private var latest: Value?
    private var hasStoredValue = false
    private var error: HSError?
    private var hasRefreshed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Creates a library part.
    ///
    /// - Parameters:
    ///   - clock: The clock used to space re-reads of an incomplete page.
    ///   - isComplete: Reports whether a value carries the whole page; a false
    ///     value is read again every 10 seconds, at most 12 times.
    ///   - refreshOnEveryAppear: Whether each follow refreshes the value; false
    ///     refreshes only the first time, for lists a refresh redraws at random.
    ///   - stream: Produces the stream of stored values.
    ///   - refresh: Refreshes the value from the server and returns its error.
    package init(
        clock: any HSTiming = SystemTiming(),
        isComplete: @escaping (Value) -> Bool = { _ in true },
        refreshOnEveryAppear: Bool = true,
        stream: @escaping @MainActor () -> AsyncStream<Value?>,
        refresh: @escaping @MainActor () async -> HSError?
    ) {
        self.clock = clock
        self.isComplete = isComplete
        self.refreshOnEveryAppear = refreshOnEveryAppear
        self.updates = stream
        self.performRefresh = refresh
    }

    /// Consumes the stored values and refreshes once, re-reading an incomplete
    /// page, until the calling task is cancelled.
    package func follow() async {
        let updates = self.updates()
        let consumer = Task { @MainActor [weak self] in
            for await value in updates {
                guard let self else { return }
                self.receive(value)
            }
        }
        await withTaskCancellationHandler {
            await pollLoop()
            // Keep following the stored value after the first refresh, until
            // the calling task is cancelled or the stream ends.
            await consumer.value
        } onCancel: {
            consumer.cancel()
        }
    }

    /// Refreshes the value from the server and records the result.
    ///
    /// A cancelled refresh leaves the phase unchanged.
    ///
    /// - Returns: True when the refresh finished with an answer.
    @discardableResult
    package func refresh() async -> Bool {
        let result = await performRefresh()
        if result == .cancelled { return false }
        error = result
        return true
    }

    /// Refreshes once, then re-reads an incomplete page every 10 seconds, at
    /// most 12 times.
    private func pollLoop() async {
        if !hasRefreshed || refreshOnEveryAppear {
            if await refresh() {
                hasRefreshed = true
            }
        }
        var polls = 0
        while !Task.isCancelled {
            guard let value = latest else {
                await waitForValue()
                continue
            }
            guard !isComplete(value), polls < 12 else { return }
            do {
                try await clock.sleep(for: 10)
            } catch {
                return
            }
            guard !Task.isCancelled, let current = latest, !isComplete(current) else { return }
            polls += 1
            await refresh()
        }
    }

    /// Suspends until a stored value arrives or the calling task is cancelled.
    private func waitForValue() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.wakeWaiters()
            }
        }
    }

    /// Records one stored value; nil means nothing is stored.
    ///
    /// A value that vanishes after one was stored refreshes the part, so a page
    /// removed elsewhere ends in not found instead of waiting forever.
    private func receive(_ value: Value?) {
        if value == nil {
            if hasStoredValue {
                hasStoredValue = false
                Task { [weak self] in
                    await self?.refresh()
                }
            }
        } else {
            hasStoredValue = true
        }
        latest = value
        wakeWaiters()
    }

    /// Resumes every task waiting for a stored value.
    private func wakeWaiters() {
        let pending = waiters
        waiters = []
        for waiter in pending {
            waiter.resume()
        }
    }
}

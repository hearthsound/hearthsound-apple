// SPDX-License-Identifier: MPL-2.0
// FakeTransfers: a DownloadTransferring that records starts and cancels and emits events on demand.
import Foundation
import HSModel
import HSTransport

/// A download transfer runner for tests and previews.
package final class FakeTransfers: DownloadTransferring, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<TransferEvent>.Continuation] = [:]
    private var startRecords: [(URLRequest, TransferJob)] = []
    private var cancelRecords: [Set<String>] = []
    private var runningJobs: [TransferJob] = []
    private var isInvalidated = false
    /// Called synchronously when `invalidate` runs.
    package var onInvalidate: (@Sendable () -> Void)?

    /// Creates a fake with no listeners yet.
    package init() {}

    /// The requests started, with their jobs.
    package var starts: [(URLRequest, TransferJob)] {
        lock.withLock { startRecords }
    }

    /// The sets of song ids passed to `cancel`.
    package var cancels: [Set<String>] {
        lock.withLock { cancelRecords }
    }

    /// Whether `invalidate` was called.
    package var invalidated: Bool {
        lock.withLock { isInvalidated }
    }

    /// The jobs currently running; change through `running`.
    package var running: [TransferJob] {
        get { lock.withLock { runningJobs } }
        set { lock.withLock { runningJobs = newValue } }
    }

    /// A stream of the events emitted with `emit`; every call has its own listener.
    package func events() -> AsyncStream<TransferEvent> {
        AsyncStream { continuation in
            let id = UUID()
            lock.withLock { continuations[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.continuations.removeValue(forKey: id) }
            }
        }
    }

    /// Records a started transfer and adds it to the running jobs.
    package func start(_ request: URLRequest, job: TransferJob) {
        lock.withLock {
            startRecords.append((request, job))
            runningJobs.append(job)
        }
    }

    /// The jobs currently running.
    package func running() async -> [TransferJob] {
        running
    }

    /// Records a cancel and stops the matching jobs.
    package func cancel(songIDs: Set<String>) async {
        lock.withLock {
            cancelRecords.append(songIDs)
            runningJobs.removeAll { songIDs.contains($0.songID) }
        }
    }

    /// Marks the fake invalidated.
    package func invalidate() async {
        let hook = lock.withLock { () -> (@Sendable () -> Void)? in
            isInvalidated = true
            runningJobs = []
            let current = onInvalidate
            onInvalidate = nil
            return current
        }
        hook?()
    }

    /// Emits one event to every listener.
    package func emit(_ event: TransferEvent) {
        let listeners = lock.withLock { Array(continuations.values) }
        for listener in listeners {
            listener.yield(event)
        }
    }
}

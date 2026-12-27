// SPDX-License-Identifier: MPL-2.0
// ManualClock: a test clock that moves only when the test advances it.
import Foundation
import HSTransport

/// An instant on a `ManualClock` timeline.
public struct ManualInstant: InstantProtocol, Hashable, Comparable, Sendable, CustomStringConvertible {
    /// The duration type of the instant.
    public typealias Duration = Swift.Duration
    /// The offset from the clock's zero point.
    public let offset: Swift.Duration

    /// Creates an instant at the given offset.
    public init(offset: Swift.Duration) {
        self.offset = offset
    }

    /// Returns an instant moved forward by `duration`.
    public func advanced(by duration: Swift.Duration) -> ManualInstant {
        ManualInstant(offset: offset + duration)
    }

    /// Returns the duration from this instant to `other`.
    public func duration(to other: ManualInstant) -> Swift.Duration {
        other.offset - offset
    }

    /// Orders instants by their offset.
    public static func < (lhs: ManualInstant, rhs: ManualInstant) -> Bool {
        lhs.offset < rhs.offset
    }

    /// A textual description of the offset.
    public var description: String { "\(offset)" }
}

/// A clock for tests: time moves only when the test calls `advance(by:)`.
///
/// Sleeping on the clock suspends until the deadline is reached through
/// `advance(by:)` or the sleeping task is cancelled.
public final class ManualClock: Clock, @unchecked Sendable {
    /// The instant type of the clock.
    public typealias Instant = ManualInstant
    /// The duration type of the clock.
    public typealias Duration = Swift.Duration

    /// The lock-protected state shared by all copies of the clock.
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var current: Swift.Duration = .zero
        var nextID = 0
        var waiters: [Int: (deadline: Swift.Duration, continuation: CheckedContinuation<Void, any Error>)] = [:]
    }

    private let state = State()

    /// Creates a clock at time zero.
    public init() {}

    /// The current instant.
    public var now: Instant {
        state.lock.lock()
        defer { state.lock.unlock() }
        return ManualInstant(offset: state.current)
    }

    /// The smallest resolution the clock reports.
    public var minimumResolution: Swift.Duration { .zero }

    /// Suspends until the clock reaches `deadline` or the task is cancelled.
    public func sleep(until deadline: Instant, tolerance: Swift.Duration?) async throws {
        let target = deadline.offset
        guard let id = registerSleep(target: target) else { return }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                state.lock.lock()
                if Task.isCancelled {
                    state.lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if state.current >= target {
                    state.lock.unlock()
                    continuation.resume()
                    return
                }
                state.waiters[id] = (target, continuation)
                state.lock.unlock()
            }
        } onCancel: {
            state.lock.lock()
            let waiter = state.waiters.removeValue(forKey: id)
            state.lock.unlock()
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Registers a waiter for `target` and returns its id, or nil when the
    /// deadline has already passed.
    private func registerSleep(target: Swift.Duration) -> Int? {
        state.lock.lock()
        defer { state.lock.unlock() }
        if state.current >= target {
            return nil
        }
        let id = state.nextID
        state.nextID += 1
        return id
    }

    /// The number of sleeps currently waiting on the clock, for tests.
    public var pendingSleepers: Int {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.waiters.count
    }

    /// The deadlines of the sleeps waiting on the clock, in seconds, for tests.
    public var pendingDeadlineSeconds: [TimeInterval] {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.waiters.values.map { waiter in
            let components = waiter.deadline.components
            return Double(components.seconds) + Double(components.attoseconds) * 1e-18
        }
    }

    /// Advances time by `duration` and resumes every sleep whose deadline is reached.
    public func advance(by duration: Swift.Duration) {
        var ready: [CheckedContinuation<Void, any Error>] = []
        state.lock.lock()
        state.current += duration
        let current = state.current
        let due = state.waiters.filter { $0.value.deadline <= current }.map(\.key)
        for id in due {
            if let waiter = state.waiters.removeValue(forKey: id) {
                ready.append(waiter.continuation)
            }
        }
        state.lock.unlock()
        for continuation in ready {
            continuation.resume()
        }
    }
}

extension ManualClock: HSTiming {
    /// The current manual time in seconds.
    public var currentSeconds: TimeInterval {
        let components = now.offset.components
        return Double(components.seconds) + Double(components.attoseconds) * 1e-18
    }

    /// Suspends until the manual time advances by `duration` or the task is cancelled.
    public func sleep(for duration: TimeInterval) async throws {
        guard duration > 0 else { return }
        try await sleep(until: now.advanced(by: .seconds(duration)), tolerance: nil)
    }
}

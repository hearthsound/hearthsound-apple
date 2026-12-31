// SPDX-License-Identifier: MPL-2.0
// LibraryStreams: combining stored value streams of one screen into one part value.
import Foundation

/// Combines stored value streams into one stream for a screen's part.
///
/// A nil value means nothing is stored yet, as in the source streams.
@MainActor
package enum LibraryStreams {
    /// Combines two stored value streams.
    ///
    /// - Parameters:
    ///   - first: The first stored value stream.
    ///   - second: The second stored value stream.
    ///   - transform: Builds the combined value from the latest values; nil
    ///     while nothing is stored.
    /// - Returns: A stream yielding the combined value on every change.
    package static func combine<A: Sendable, B: Sendable, C: Sendable>(
        _ first: AsyncStream<A?>,
        _ second: AsyncStream<B?>,
        transform: @escaping @MainActor (A?, B?) -> C?
    ) -> AsyncStream<C?> {
        AsyncStream { continuation in
            let merger = Merger(continuation: continuation, transform: transform)
            let firstTask = Task { @MainActor in
                for await value in first {
                    merger.setFirst(value)
                }
                merger.endFirst()
            }
            let secondTask = Task { @MainActor in
                for await value in second {
                    merger.setSecond(value)
                }
                merger.endSecond()
            }
            continuation.onTermination = { _ in
                firstTask.cancel()
                secondTask.cancel()
            }
        }
    }

    /// Maps every value of one stored value stream, preserving nil.
    ///
    /// - Parameters:
    ///   - stream: The stored value stream.
    ///   - transform: Builds the mapped value from each stored value.
    /// - Returns: A stream yielding the mapped values.
    package static func map<A: Sendable, B: Sendable>(
        _ stream: AsyncStream<A?>,
        transform: @escaping @MainActor (A?) -> B?
    ) -> AsyncStream<B?> {
        AsyncStream { continuation in
            let task = Task { @MainActor in
                for await value in stream {
                    continuation.yield(transform(value))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

/// The main-actor state merging two streams into one continuation.
@MainActor
private final class Merger<A: Sendable, B: Sendable, C: Sendable> {
    private var first: A?
    private var second: B?
    private var hasFirst = false
    private var hasSecond = false
    private var firstEnded = false
    private var secondEnded = false
    private var finished = false
    private let continuation: AsyncStream<C?>.Continuation
    private let transform: @MainActor (A?, B?) -> C?

    /// Creates a merger over one continuation and transform.
    init(
        continuation: AsyncStream<C?>.Continuation,
        transform: @escaping @MainActor (A?, B?) -> C?
    ) {
        self.continuation = continuation
        self.transform = transform
    }

    /// Records a value from the first stream and yields the combined value.
    func setFirst(_ value: A?) {
        first = value
        hasFirst = true
        yieldIfReady()
    }

    /// Records a value from the second stream and yields the combined value.
    func setSecond(_ value: B?) {
        second = value
        hasSecond = true
        yieldIfReady()
    }

    /// Yields the combined value once both streams delivered at least once.
    private func yieldIfReady() {
        guard hasFirst, hasSecond else { return }
        continuation.yield(transform(first, second))
    }

    /// Records that the first stream ended; finishes when both ended.
    func endFirst() {
        firstEnded = true
        finishIfEnded()
    }

    /// Records that the second stream ended; finishes when both ended.
    func endSecond() {
        secondEnded = true
        finishIfEnded()
    }

    /// Finishes the continuation once both streams ended.
    private func finishIfEnded() {
        guard !finished, firstEnded, secondEnded else { return }
        finished = true
        continuation.finish()
    }
}

/// Two optional values of different types, for nesting stream combinations.
package struct PairBox<First: Sendable, Second: Sendable>: Sendable {
    /// The first value, when known.
    package let first: First?
    /// The second value, when known.
    package let second: Second?

    /// Creates a pair.
    package init(_ first: First?, _ second: Second?) {
        self.first = first
        self.second = second
    }
}

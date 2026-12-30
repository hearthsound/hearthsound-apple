// SPDX-License-Identifier: MPL-2.0
// TestSupport: fixtures, byte sources, a fake PCM output and event helpers for HSAudioEngineTests.
import CoreMedia
import Foundation
import HSModel
import HSPlayback
import HSTestSupport
import HSTransport
@testable import HSAudioEngine

/// Loads the audio fixtures copied into the test bundle.
enum Fixtures {
    /// Returns the URL of a fixture in the bundle's `Fixtures` directory.
    static func url(_ name: String) throws -> URL {
        if let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures") {
            return url
        }
        if let url = Bundle.module.url(forResource: name, withExtension: nil) {
            return url
        }
        throw HSError.invalid(detail: "Missing fixture \(name).")
    }

    /// Returns the bytes of a fixture.
    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: try url(name))
    }
}

/// An in-memory byte source over fixture data.
final class DataByteSource: ByteSource, @unchecked Sendable {
    /// Whether the source is exposed as random access.
    let isRandomAccess: Bool
    /// The encoded bytes.
    private let data: Data
    /// The largest number of bytes one read returns.
    private let maxRead: Int
    private let lock = NSLock()
    private var closed = false

    /// Creates a source over encoded bytes.
    init(data: Data, isRandomAccess: Bool, maxRead: Int = .max) {
        self.data = data
        self.isRandomAccess = isRandomAccess
        self.maxRead = max(1, maxRead)
    }

    /// Every byte is present.
    var receivedBytes: Int64 {
        Int64(data.count)
    }

    /// The in-memory source is complete.
    var isComplete: Bool {
        true
    }

    /// The total number of bytes.
    func length() throws -> Int64 {
        Int64(data.count)
    }

    /// Copies bytes at an offset into the buffer.
    func read(
        at offset: Int64,
        into buffer: UnsafeMutableRawBufferPointer,
        isCancelled: @Sendable () -> Bool
    ) throws -> Int {
        lock.lock()
        let isClosed = closed
        lock.unlock()
        if isClosed || isCancelled() {
            throw HSError.cancelled
        }
        guard offset >= 0, offset < Int64(data.count), let base = buffer.baseAddress else {
            return 0
        }
        let count = min(buffer.count, data.count - Int(offset), maxRead)
        data.withUnsafeBytes { raw in
            if let source = raw.baseAddress {
                memcpy(base, source.advanced(by: Int(offset)), count)
            }
        }
        return count
    }

    /// Does nothing for an in-memory source.
    func wakeReaders() {}

    /// Marks the source closed.
    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }
}

/// A source that fails every call with a chosen error.
final class FailingSource: ByteSource, @unchecked Sendable {
    /// Random access lookup path.
    let isRandomAccess = true
    private let error: HSError

    /// Creates a source failing with `error`.
    init(error: HSError) {
        self.error = error
    }

    /// No bytes were received.
    var receivedBytes: Int64 { 0 }

    /// The source never completes.
    var isComplete: Bool { false }

    /// Fails with the configured error.
    func length() throws -> Int64 {
        throw error
    }

    /// Fails with the configured error.
    func read(
        at offset: Int64,
        into buffer: UnsafeMutableRawBufferPointer,
        isCancelled: @Sendable () -> Bool
    ) throws -> Int {
        throw error
    }

    /// Does nothing.
    func wakeReaders() {}

    /// Does nothing.
    func close() {}
}

/// A random-access WAV source that serves only up to a byte limit and blocks
/// further reads until the limit is raised, then serves the whole file.
final class GatedSource: ByteSource, @unchecked Sendable {
    /// Whether the source is exposed as random access.
    let isRandomAccess: Bool
    private let data: Data
    private let failAtLimit: Bool
    private let reportsComplete: Bool
    private let condition = NSCondition()
    private var limit: Int
    private var closed = false

    /// Creates a gated source whose first `initialLimit` bytes are readable.
    init(
        data: Data,
        initialLimit: Int,
        isRandomAccess: Bool = true,
        failAtLimit: Bool = false,
        reportsComplete: Bool = true
    ) {
        self.data = data
        self.isRandomAccess = isRandomAccess
        self.failAtLimit = failAtLimit
        self.reportsComplete = reportsComplete
        self.limit = min(max(0, initialLimit), data.count)
    }

    /// The number of readable bytes.
    var receivedBytes: Int64 {
        condition.lock()
        defer { condition.unlock() }
        return Int64(min(limit, data.count))
    }

    /// Whether the gate allows the entire file.
    var isComplete: Bool {
        condition.lock()
        defer { condition.unlock() }
        return limit >= data.count && reportsComplete
    }

    /// The total number of bytes in the file.
    func length() throws -> Int64 {
        Int64(data.count)
    }

    /// Raises the readable limit to at least `newLimit`.
    func release(limit newLimit: Int) {
        condition.lock()
        limit = max(limit, min(newLimit, data.count))
        condition.broadcast()
        condition.unlock()
    }

    /// Reads available bytes or waits for the gate to open.
    func read(
        at offset: Int64,
        into buffer: UnsafeMutableRawBufferPointer,
        isCancelled: @Sendable () -> Bool
    ) throws -> Int {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if closed || isCancelled() {
                throw HSError.cancelled
            }
            let allowed = min(limit, data.count)
            if offset >= Int64(allowed) {
                if failAtLimit {
                    throw HSError.unreachable
                }
                if allowed >= data.count && reportsComplete {
                    return 0
                }
                condition.wait()
                continue
            }
            guard let base = buffer.baseAddress else { return 0 }
            let count = min(buffer.count, allowed - Int(offset))
            data.withUnsafeBytes { raw in
                if let source = raw.baseAddress {
                    memcpy(base, source.advanced(by: Int(offset)), count)
                }
            }
            return count
        }
    }

    /// Wakes blocked readers so they can recheck cancellation.
    func wakeReaders() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

    /// Wakes blocked readers with cancellation.
    func close() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }
}

/// A recorded `setRate` call on the fake output.
struct RateCall: Sendable {
    /// The requested rate.
    let rate: Double
    /// The clock time given for the rate change.
    let time: TimeInterval
}

/// A recorded enqueue call on the fake output.
struct EnqueuedBuffer: Sendable {
    /// The sample count reported by the ready sample buffer.
    let frames: Int
    /// The buffer's presentation timestamp in seconds.
    let pts: TimeInterval
    /// The buffer's duration in seconds.
    let duration: TimeInterval
    /// How many flushes had happened before this enqueue.
    let afterFlush: Int
}

/// A fake output that advances its clock from a `ManualClock` while rate is one.
actor FakePCMOutput: PCMOutput {
    /// Output events the test can trigger.
    nonisolated let events: AsyncStream<PCMOutputEvent>
    private let continuation: AsyncStream<PCMOutputEvent>.Continuation
    private let clock: ManualClock
    private let capacity: TimeInterval?
    private var rate: Double = 0
    private var baseTime: TimeInterval = 0
    private var rateStartClock: TimeInterval = 0
    private(set) var flushCount = 0
    private(set) var flushFromCount = 0
    private(set) var rebuildCount = 0
    private(set) var setRateCalls: [RateCall] = []
    private(set) var enqueued: [EnqueuedBuffer] = []
    private(set) var totalQueuedSeconds: TimeInterval = 0
    private var suggestFlushNext = false
    private var suggestConfigChangeNext = false
    private var failEnqueueCount = 0
    private var needsRebuild = false
    private var flushMark = 0
    private var flushFromAnswer = true
    private var capacityWaiter: Task<Void, Never>?
    private var flushHoldCount = 0
    private var flushRelease: CheckedContinuation<Void, Never>?
    private(set) var isHoldingFlush = false

    /// Creates a fake output driven by `clock`.
    ///
    /// - Parameters:
    ///   - clock: The manual clock the output and its tests share.
    ///   - capacity: The seconds of audio ahead of the clock at which `enqueue`
    ///     suspends until the clock moves on; nil never suspends.
    init(clock: ManualClock, capacity: TimeInterval? = nil) {
        self.clock = clock
        self.capacity = capacity
        let (stream, continuation) = AsyncStream<PCMOutputEvent>.makeStream()
        events = stream
        self.continuation = continuation
    }

    /// Enqueues one sample buffer, recording its timing.
    func enqueue(_ buffer: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>) async -> PCMOutputEnqueueResult {
        if failEnqueueCount > 0 {
            failEnqueueCount -= 1
            needsRebuild = true
            return .failed(.invalid(detail: "The audio output failed."))
        }
        let frames = Int(buffer.sampleCount)
        let pts = buffer.presentationTimeStamp.seconds
        let duration = buffer.duration.seconds
        if let capacity {
            let mark = flushMark
            while pts + duration - clock.currentSeconds >= capacity {
                let moved = await waitForClockOrFlush(past: mark)
                if !moved {
                    return .cancelled
                }
            }
        }
        enqueued.append(EnqueuedBuffer(frames: frames, pts: pts, duration: duration, afterFlush: flushCount))
        if duration.isFinite {
            totalQueuedSeconds += duration
        }
        if suggestFlushNext {
            suggestFlushNext = false
            return .flushSuggested([.wasFlushedAutomatically(at: currentTimeValue())])
        }
        if suggestConfigChangeNext {
            suggestConfigChangeNext = false
            return .flushSuggested([.outputConfigurationChanged])
        }
        return .enqueued
    }

    /// Waits until the manual clock moves on, or the output is flushed while waiting.
    ///
    /// - Parameter mark: The flush mark before the wait.
    /// - Returns: True when the clock moved on without a flush; false when the output flushed.
    private func waitForClockOrFlush(past mark: Int) async -> Bool {
        if flushMark != mark {
            return false
        }
        let sleeper = Task { [clock] in
            _ = try? await clock.sleep(for: 0.05)
        }
        capacityWaiter = sleeper
        await sleeper.value
        capacityWaiter = nil
        return flushMark == mark
    }

    /// Counts a flush, rebuilding first when the output failed.
    func flush() async {
        if needsRebuild {
            await rebuild()
        }
        flushCount += 1
        flushMark += 1
        capacityWaiter?.cancel()
        capacityWaiter = nil
        if flushHoldCount > 0 {
            flushHoldCount -= 1
            isHoldingFlush = true
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                flushRelease = continuation
            }
            isHoldingFlush = false
        }
    }

    /// Makes the next full flush wait until `releaseFlush()` is called.
    func holdNextFlush() {
        flushHoldCount += 1
    }

    /// Releases a flush held by `holdNextFlush()`.
    func releaseFlush() {
        flushRelease?.resume()
        flushRelease = nil
    }

    /// Drops recorded buffers at or after a timeline time, answering as configured.
    ///
    /// - Parameter time: The timeline time from which buffers are dropped.
    /// - Returns: The configured answer; false leaves the recorded buffers in place.
    func flush(from time: CMTime) async -> Bool {
        flushFromCount += 1
        flushMark += 1
        capacityWaiter?.cancel()
        capacityWaiter = nil
        guard flushFromAnswer else { return false }
        let boundary = time.seconds
        enqueued.removeAll { $0.pts >= boundary - 1e-9 }
        return true
    }

    /// Makes `flush(from:)` answer the given result; false leaves the buffers queued.
    func setFlushFromAnswer(_ answer: Bool) {
        flushFromAnswer = answer
    }

    /// Makes the next enqueue suggest a flush because the output configuration changed.
    func setSuggestConfigChangeNext() {
        suggestConfigChangeNext = true
    }

    /// Counts a rebuild.
    func rebuild() async {
        rebuildCount += 1
        needsRebuild = false
    }

    /// Sets the rate and repositions the clock to the given time.
    func setRate(_ newRate: Double, at time: CMTime) async {
        let now = clock.currentSeconds
        let seconds = time.seconds
        if rate != 0 {
            baseTime += now - rateStartClock
        }
        if seconds.isFinite {
            baseTime = seconds
        }
        rateStartClock = now
        rate = newRate
        setRateCalls.append(RateCall(rate: newRate, time: baseTime))
    }

    /// Returns the fake clock at the current time.
    func currentTime() async -> CMTime {
        currentTimeValue()
    }

    /// Computes the fake clock time synchronously inside the actor.
    private func currentTimeValue() -> CMTime {
        let elapsed = clock.currentSeconds - rateStartClock
        let seconds = baseTime + (rate != 0 ? elapsed : 0)
        return CMTime(seconds: seconds, preferredTimescale: 600)
    }

    /// Emits an unsolicited output event.
    func emit(_ event: PCMOutputEvent) {
        continuation.yield(event)
    }

    /// Makes the next enqueue report a suggested flush.
    func setSuggestFlushNext() {
        suggestFlushNext = true
    }

    /// Makes the next enqueue fail, counting consecutive calls.
    func setFailNextEnqueue() {
        failEnqueueCount += 1
    }

    /// The fake clock time in seconds.
    func nowSeconds() async -> TimeInterval {
        let elapsed = clock.currentSeconds - rateStartClock
        return baseTime + (rate != 0 ? elapsed : 0)
    }
}

/// Accumulates engine events and waits for matches by polling.
actor EventLog {
    private var items: [EngineEvent] = []

    /// Appends an engine event.
    func append(_ event: EngineEvent) {
        items.append(event)
    }

    /// Returns all recorded events.
    func all() -> [EngineEvent] {
        items
    }

    /// Waits for the `occurrence`-th event matching `predicate`.
    func waitFor(
        _ predicate: @escaping @Sendable (EngineEvent) -> Bool,
        occurrence: Int = 1,
        timeout: TimeInterval = 20
    ) async -> EngineEvent? {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while true {
            var matched = 0
            for item in items where predicate(item) {
                matched += 1
                if matched == occurrence {
                    return item
                }
            }
            if ContinuousClock.now >= deadline {
                return nil
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Waits for the `occurrence`-th event of a kind.
    func waitForKind(_ kind: EngineEvent.Kind, occurrence: Int = 1, timeout: TimeInterval = 20) async -> EngineEvent? {
        await waitFor({ $0.kind == kind }, occurrence: occurrence, timeout: timeout)
    }

    /// Waits for a position event whose value is at least `minimum`.
    func waitForPosition(atLeast minimum: TimeInterval, timeout: TimeInterval = 20) async -> EngineEvent? {
        await waitFor({ event in
            if case .position(let value, _) = event.kind {
                return value >= minimum
            }
            return false
        }, timeout: timeout)
    }

    /// Counts recorded events matching `predicate`.
    func count(where predicate: @escaping @Sendable (EngineEvent) -> Bool) -> Int {
        items.filter(predicate).count
    }

    /// The latest position value and received extent, if any.
    func latestPosition() -> (value: TimeInterval, received: TimeInterval?)? {
        for item in items.reversed() {
            if case .position(let value, let received) = item.kind {
                return (value, received)
            }
        }
        return nil
    }
}

/// Polls a condition until it becomes true or the timeout passes.
func waitUntil(
    timeout: TimeInterval = 20,
    _ condition: @escaping @Sendable () async -> Bool
) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
    while ContinuousClock.now < deadline {
        if await condition() {
            return
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

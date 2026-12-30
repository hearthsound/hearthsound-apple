// SPDX-License-Identifier: MPL-2.0
// Fakes: test doubles for the audio engine, audio session and media publisher.
import Foundation
import HSModel
import HSPlayback

/// A recording audio engine whose events the test emits.
public final class FakeEngine: AudioEngine, @unchecked Sendable {
    /// One recorded load call.
    public struct LoadRecord: Sendable {
        /// The loaded item.
        public let item: EngineItem
        /// The position the engine was asked to start at.
        public let position: TimeInterval
        /// Whether the load asked to play.
        public let playing: Bool
    }

    private let lock = NSLock()
    private let relay = EventRelay<EngineEvent>()
    private var loads: [LoadRecord] = []
    private var seeks: [TimeInterval] = []
    private var recordedSeekTokens: [Int] = []
    private var nextItems: [EngineItem?] = []
    private var replacements: [(item: EngineItem, shift: TimeInterval)] = []
    private var plays = 0
    private var pauses = 0
    private var stops = 0
    private var resets = 0
    private var seekAnswer = true

    /// Creates an engine with no loaded item.
    public init() {}

    /// Returns a fresh event stream for the caller.
    public func events() -> AsyncStream<EngineEvent> {
        relay.stream()
    }

    /// Every recorded load call.
    public var loadRecords: [LoadRecord] {
        lock.withLock { loads }
    }

    /// Every recorded seek position.
    public var seekPositions: [TimeInterval] {
        lock.withLock { seeks }
    }

    /// Every recorded seek token, in the same order as `seekPositions`.
    public var seekTokens: [Int] {
        lock.withLock { recordedSeekTokens }
    }

    /// Every recorded `setNext` call; nil means the prepared item was removed.
    public var nextCalls: [EngineItem?] {
        lock.withLock { nextItems }
    }

    /// Every recorded `replaceCurrent` call.
    public var replaceCalls: [(item: EngineItem, shift: TimeInterval)] {
        lock.withLock { replacements }
    }

    /// The number of play calls.
    public var playCount: Int {
        lock.withLock { plays }
    }

    /// The number of pause calls.
    public var pauseCount: Int {
        lock.withLock { pauses }
    }

    /// The number of stop calls.
    public var stopCount: Int {
        lock.withLock { stops }
    }

    /// The number of reset calls.
    public var resetCount: Int {
        lock.withLock { resets }
    }

    /// The answer `seek(to:)` returns; true by default.
    public var seekResult: Bool {
        get { lock.withLock { seekAnswer } }
        set { lock.withLock { seekAnswer = newValue } }
    }

    /// Records a load.
    public func load(_ item: EngineItem, at position: TimeInterval, playing: Bool) async {
        lock.withLock {
            loads.append(LoadRecord(item: item, position: position, playing: playing))
        }
    }

    /// Records a play.
    public func play() async {
        lock.withLock { plays += 1 }
    }

    /// Records a pause.
    public func pause() async {
        lock.withLock { pauses += 1 }
    }

    /// Records a seek and returns the configured answer.
    public func seek(to position: TimeInterval, token: Int) async -> Bool {
        lock.withLock {
            seeks.append(position)
            recordedSeekTokens.append(token)
            return seekAnswer
        }
    }

    /// Records a prepared next item, or its removal.
    public func setNext(_ item: EngineItem?) async {
        lock.withLock { nextItems.append(item) }
    }

    /// Records a better file for the loaded song.
    public func replaceCurrent(with item: EngineItem, shift: TimeInterval) async {
        lock.withLock { replacements.append((item, shift)) }
    }

    /// Records a stop.
    public func stop() async {
        lock.withLock { stops += 1 }
    }

    /// Records a reset.
    public func reset() async {
        lock.withLock { resets += 1 }
    }

    /// Emits one engine event.
    public func emit(_ kind: EngineEvent.Kind, token: Int) {
        relay.yield(EngineEvent(token: token, kind: kind))
    }

    /// Finishes the event stream.
    public func finish() {
        relay.finish()
    }
}

/// A recording audio session controller whose events the test emits.
@MainActor
public final class FakeSession: AudioSessionControlling {
    private let relay = EventRelay<AudioSessionEvent>()
    /// The number of activate calls that succeeded.
    public private(set) var activateCount = 0
    /// The number of deactivate calls.
    public private(set) var deactivateCount = 0
    /// When set, `activate()` throws it.
    public var activationError: (any Error)?

    /// Creates a session with no activation yet.
    public init() {}

    /// Returns a fresh event stream for the caller.
    public func events() -> AsyncStream<AudioSessionEvent> {
        relay.stream()
    }

    /// Activates, or throws the configured error.
    public func activate() async throws {
        if let activationError {
            throw activationError
        }
        activateCount += 1
    }

    /// Records a deactivation.
    public func deactivate() {
        deactivateCount += 1
    }

    /// Emits one session event.
    public func emit(_ event: AudioSessionEvent) {
        relay.yield(event)
    }

    /// Finishes the event stream.
    public func finish() {
        relay.finish()
    }
}

/// A recording Now Playing publisher.
@MainActor
public final class FakeMediaPublisher: SystemMediaPublishing {
    /// The command handler.
    public var commands: (any MediaCommandHandling)?
    /// Every published state in order, including clears.
    public private(set) var states: [NowPlayingState?] = []

    /// Creates a publisher with no states.
    public init() {}

    /// The last published state, or nil when cleared or never published.
    public var lastState: NowPlayingState? {
        states.last ?? nil
    }

    /// Records a published state.
    public func publish(_ state: NowPlayingState?) {
        states.append(state)
    }
}

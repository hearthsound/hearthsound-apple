// SPDX-License-Identifier: MPL-2.0
// SampleBufferEngine: the CoreMedia sample-buffer audio engine.
import CoreMedia
import Foundation
import HSModel
import HSPlayback
import HSTransport

/// Metadata pushed by the decoder thread before the first PCM chunk.
struct PCMChunkMetadata: Sendable {
    /// The output PCM layout.
    let format: PCMFormat
    /// The source duration when known.
    let duration: TimeInterval?
}

/// An event from the decode thread to the engine.
enum ChunkQueueEvent: Sendable {
    /// Decoder metadata became available.
    case metadata(PCMChunkMetadata)
    /// A decoded PCM chunk became available.
    case chunk(PCMChunk)
    /// The decoder reached the end of the source.
    case finished
    /// The decoder failed.
    case failed(HSError)
    /// The item was cancelled.
    case cancelled
}

/// A bounded single-consumer queue bridging the blocking decode thread and
/// the engine actor without blocking a cooperative thread.
final class ChunkQueue: @unchecked Sendable {
    private let condition = NSCondition()
    private let capacity: Int
    private var chunks: [PCMChunk] = []
    private var pendingMetadata: PCMChunkMetadata?
    private var waiter: CheckedContinuation<ChunkQueueEvent, Never>?
    private var finished = false
    private var failure: HSError?
    private var cancelled = false

    /// Creates a queue holding at most `capacity` chunks.
    init(capacity: Int = 16) {
        self.capacity = capacity
    }

    /// Publishes decoder metadata, waking a waiting consumer.
    func pushMetadata(format: PCMFormat, duration: TimeInterval?) -> Bool {
        let metadata = PCMChunkMetadata(format: format, duration: duration)
        condition.lock()
        if cancelled {
            condition.unlock()
            return false
        }
        pendingMetadata = metadata
        let waiting = waiter
        if waiting != nil {
            waiter = nil
        }
        condition.unlock()
        waiting?.resume(returning: .metadata(metadata))
        return true
    }

    /// Pushes one chunk, blocking the decode thread while the queue is full.
    func push(_ chunk: PCMChunk) -> Bool {
        condition.lock()
        while !cancelled && waiter == nil && chunks.count >= capacity {
            condition.wait()
        }
        if cancelled {
            condition.unlock()
            return false
        }
        if let waiting = waiter {
            waiter = nil
            condition.unlock()
            waiting.resume(returning: .chunk(chunk))
            return true
        }
        chunks.append(chunk)
        condition.unlock()
        return true
    }

    /// Marks the decode stream complete after all chunks were pushed.
    func finish() {
        condition.lock()
        finished = true
        let waiting = takeTerminalWaiterLocked()
        condition.unlock()
        waiting?.resume(returning: .finished)
    }

    /// Marks the decode stream failed after all earlier chunks.
    func fail(_ error: HSError) {
        condition.lock()
        failure = error
        let waiting = takeTerminalWaiterLocked()
        condition.unlock()
        waiting?.resume(returning: .failed(error))
    }

    /// Whether the queue was cancelled.
    var isCancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }

    /// Cancels the queue, dropping pending work and waking every waiter.
    func cancel() {
        condition.lock()
        cancelled = true
        chunks.removeAll()
        pendingMetadata = nil
        let waiting = waiter
        waiter = nil
        condition.broadcast()
        condition.unlock()
        waiting?.resume(returning: .cancelled)
    }

    /// Awaits the next event in order.
    func next() async -> ChunkQueueEvent {
        if let event = takePendingEvent() {
            return event
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ChunkQueueEvent, Never>) in
                if let event = registerWaiter(continuation) {
                    continuation.resume(returning: event)
                }
            }
        } onCancel: {
            cancel()
        }
    }

    /// Takes a pending event without waiting, if there is one.
    private func takePendingEvent() -> ChunkQueueEvent? {
        condition.lock()
        defer { condition.unlock() }
        return takePendingLocked()
    }

    /// Registers a waiter unless an event became available first.
    private func registerWaiter(
        _ continuation: CheckedContinuation<ChunkQueueEvent, Never>
    ) -> ChunkQueueEvent? {
        condition.lock()
        defer { condition.unlock() }
        if let event = takePendingLocked() {
            return event
        }
        waiter = continuation
        return nil
    }

    /// Removes and returns one pending event without waiting.
    private func takePendingLocked() -> ChunkQueueEvent? {
        if cancelled {
            return .cancelled
        }
        if let metadata = pendingMetadata {
            pendingMetadata = nil
            return .metadata(metadata)
        }
        if !chunks.isEmpty {
            let chunk = chunks.removeFirst()
            condition.broadcast()
            return .chunk(chunk)
        }
        if let failure {
            return .failed(failure)
        }
        if finished {
            return .finished
        }
        return nil
    }

    /// Takes the waiter when a terminal state has nothing left to drain first.
    private func takeTerminalWaiterLocked() -> CheckedContinuation<ChunkQueueEvent, Never>? {
        guard chunks.isEmpty, pendingMetadata == nil, let waiter else {
            return nil
        }
        self.waiter = nil
        return waiter
    }
}

/// The actor owning playback state, the decode thread and the output.
actor EngineCore {
    private let output: any PCMOutput
    private let clock: any HSTiming
    private let relay: EventRelay<EngineEvent>
    private let builder = SampleBufferBuilder()

    private var item: EngineItem?
    private var source: (any ByteSource)?
    private var queue: ChunkQueue?
    private var progress: DecoderProgress?
    private var pumpTask: Task<Void, Never>?
    private var tickerTask: Task<Void, Never>?
    private var outputTask: Task<Void, Never>?

    private var generation = 0
    private var currentToken = 0
    private var timeBase: TimeInterval = 0
    private var segmentStart: TimeInterval = 0
    private var intentToPlay = false
    private var started = false
    private var starved = false
    private var clockRunning = false
    private var finished = false
    private var failed = false
    private var outputRestarted = false
    private var decoderFinished = false
    private var queuedFrames: Int64 = 0
    private var queuedSeconds: TimeInterval = 0
    private var sampleRate: Double = 0
    private var channels = 0
    private var currentFormat: PCMFormat?
    private var durationEmitted = false
    private var durationSeconds: TimeInterval?
    private var sourceDuration: TimeInterval?

    /// Creates the core around an output and a clock.
    init(
        output: any PCMOutput,
        clock: any HSTiming,
        relay: EventRelay<EngineEvent>
    ) {
        self.output = output
        self.clock = clock
        self.relay = relay
    }

    /// Starts consuming output events once.
    func start() {
        guard outputTask == nil else { return }
        let stream = output.events
        outputTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.handleOutputEvent(event)
            }
        }
    }

    // MARK: - Audio engine commands

    /// Loads an item and starts it at a song position, playing or paused.
    func load(_ item: EngineItem, at position: TimeInterval, playing: Bool) async {
        start()
        teardown(closeSource: true)
        let gen = generation
        currentToken = item.token
        self.item = item
        timeBase = item.timeBase
        let offset = max(0, position)
        segmentStart = item.timeBase + offset
        intentToPlay = playing
        started = false
        starved = false
        clockRunning = false
        finished = false
        failed = false
        outputRestarted = false
        decoderFinished = false
        queuedFrames = 0
        queuedSeconds = 0
        sampleRate = 0
        channels = 0
        currentFormat = nil
        durationEmitted = false
        durationSeconds = nil
        sourceDuration = nil
        builder.reset()
        let source = item.source
        self.source = source
        let queue = ChunkQueue()
        self.queue = queue
        let progress = DecoderProgress()
        self.progress = progress
        await output.flush()
        await output.setRate(0, at: .zero)
        guard gen == generation else { return }
        if playing {
            emit(.buffering)
        } else {
            emit(.paused)
        }
        startDecoder(source: source, startOffset: offset, queue: queue, progress: progress, generation: gen)
    }

    /// Resumes playback.
    func play() async {
        guard item != nil, !failed, !finished else { return }
        if intentToPlay && clockRunning {
            return
        }
        intentToPlay = true
        if started && !starved && !clockRunning {
            let current = await output.currentTime()
            guard item != nil, !failed, !finished else { return }
            clockRunning = true
            await output.setRate(1, at: current)
            guard item != nil, !failed, !finished else { return }
            emit(.playing)
        } else {
            let gen = generation
            await evaluate(generation: gen, emitPosition: false)
            guard gen == generation, item != nil, intentToPlay, !clockRunning, !finished, !failed else {
                return
            }
            emit(.buffering)
        }
    }

    /// Pauses playback.
    func pause() async {
        guard item != nil, !failed, !finished else { return }
        if !intentToPlay && !clockRunning {
            return
        }
        intentToPlay = false
        if clockRunning {
            let current = await output.currentTime()
            guard item != nil else { return }
            clockRunning = false
            await output.setRate(0, at: current)
            guard item != nil else { return }
        }
        emit(.paused)
    }

    /// Seeks to a song position; returns false when the source cannot reach it.
    func seek(to position: TimeInterval) async -> Bool {
        await seekInternal(to: position)
    }

    /// Stops playback and releases the current item.
    func stop() async {
        teardown(closeSource: true)
        started = false
        starved = false
        clockRunning = false
        finished = false
        failed = false
        decoderFinished = false
        intentToPlay = false
        queuedFrames = 0
        queuedSeconds = 0
        await output.flush()
        await output.setRate(0, at: .zero)
    }

    /// Stops playback and recreates the output after media services restarted.
    func reset() async {
        await stop()
        await output.rebuild()
    }

    /// Stops the clock, reports the last position and fails the current item.
    private func fail(_ error: HSError, generation gen: Int) async {
        guard gen == generation, !failed else { return }
        failed = true
        clockRunning = false
        tickerTask?.cancel()
        tickerTask = nil
        let current = await output.currentTime()
        guard gen == generation else { return }
        let seconds = current.seconds
        let now = seconds.isFinite ? max(0, seconds) : 0
        await output.setRate(0, at: current)
        guard gen == generation else { return }
        let position = segmentStart + min(max(0, now), queuedSeconds)
        emit(.position(position, received: receivedSeconds()))
        emit(.failed(error))
    }

    /// Reloads the current position once for an output failure, then fails on repeat.
    private func outputFailed(_ error: HSError, generation gen: Int) async {
        if !outputRestarted {
            outputRestarted = true
            await reloadAtCurrentPosition(generation: gen)
        } else {
            await fail(error, generation: gen)
        }
    }

    // MARK: - Lifecycle helpers

    /// Invalidates current tasks, optionally closes the source, and forgets the item.
    private func teardown(closeSource: Bool) {
        generation += 1
        pumpTask?.cancel()
        pumpTask = nil
        tickerTask?.cancel()
        tickerTask = nil
        queue?.cancel()
        queue = nil
        progress = nil
        if closeSource {
            source?.close()
        }
        source = nil
        item = nil
    }

    /// Spawns the blocking decode thread and its pump and ticker tasks.
    private func startDecoder(
        source: any ByteSource,
        startOffset: TimeInterval,
        queue: ChunkQueue,
        progress: DecoderProgress,
        generation gen: Int
    ) {
        let thread = Thread {
            EngineCore.decodeLoop(
                source: source,
                startOffset: startOffset,
                queue: queue,
                progress: progress
            )
        }
        thread.name = "HearthsoundAudioDecoder"
        thread.stackSize = 512 * 1024
        thread.start()
        pumpTask = Task { [weak self] in
            guard let self else { return }
            await self.pump(queue: queue, generation: gen)
        }
        tickerTask = Task { [weak self] in
            guard let self else { return }
            await self.runTicker(generation: gen)
        }
    }

    /// Decodes chunks on a dedicated thread and pushes them into the queue.
    private static func decodeLoop(
        source: any ByteSource,
        startOffset: TimeInterval,
        queue: ChunkQueue,
        progress: DecoderProgress
    ) {
        let decoder: any PCMDecoding
        do {
            if source.isRandomAccess {
                decoder = try RandomAccessDecoder(
                    source: source,
                    startingAt: startOffset,
                    isCancelled: { queue.isCancelled }
                )
            } else {
                decoder = try StreamDecoder(
                    source: source,
                    skipSeconds: startOffset,
                    progress: progress,
                    isCancelled: { queue.isCancelled }
                )
            }
        } catch let error as HSError {
            if error != .cancelled {
                queue.fail(error)
            }
            return
        } catch {
            queue.fail(.decoding)
            return
        }
        defer { decoder.close() }
        if let format = decoder.format {
            guard queue.pushMetadata(format: format, duration: decoder.duration) else { return }
        }
        while true {
            do {
                guard let chunk = try decoder.nextChunk(maxFrames: 4096) else {
                    queue.finish()
                    return
                }
                guard queue.push(chunk) else { return }
            } catch let error as HSError {
                if error != .cancelled {
                    queue.fail(error)
                }
                return
            } catch {
                queue.fail(.decoding)
                return
            }
        }
    }

    // MARK: - Pump and ticker

    /// Drains the chunk queue into the output.
    private func pump(queue: ChunkQueue, generation gen: Int) async {
        while true {
            let event = await queue.next()
            guard gen == generation else { return }
            switch event {
            case .metadata(let metadata):
                apply(metadata)
            case .chunk(let chunk):
                await enqueue(chunk, generation: gen)
                if gen != generation { return }
            case .finished:
                await decoderDidFinish(generation: gen)
                return
            case .failed(let error):
                decoderFinished = true
                await fail(error, generation: gen)
                return
            case .cancelled:
                return
            }
        }
    }

    /// Stores decoder metadata and reports the duration when known.
    private func apply(_ metadata: PCMChunkMetadata) {
        currentFormat = metadata.format
        sampleRate = metadata.format.sampleRate
        channels = metadata.format.channels
        if let duration = metadata.duration {
            sourceDuration = duration
            if !durationEmitted {
                durationEmitted = true
                let total = timeBase + duration
                durationSeconds = total
                emit(.duration(total))
            }
        }
    }

    /// Builds a sample buffer for one chunk and enqueues it.
    private func enqueue(_ chunk: PCMChunk, generation gen: Int) async {
        guard gen == generation, !failed, !finished else { return }
        let format = PCMFormat(sampleRate: chunk.sampleRate, channels: chunk.channels)
        if currentFormat != format {
            currentFormat = format
            sampleRate = chunk.sampleRate
            channels = chunk.channels
        }
        let timescale = CMTimeScale(chunk.sampleRate.rounded())
        guard timescale > 0 else {
            await fail(.decoding, generation: gen)
            return
        }
        let timestamp = CMTime(value: CMTimeValue(queuedFrames), timescale: timescale)
        do {
            let buffer = try builder.makeReadyBuffer(
                data: chunk.data,
                frameCount: chunk.frameCount,
                format: format,
                presentationTimeStamp: timestamp
            )
            let result = await output.enqueue(buffer)
            guard gen == generation else { return }
            switch result {
            case .enqueued:
                queuedFrames += Int64(chunk.frameCount)
                queuedSeconds += Double(chunk.frameCount) / chunk.sampleRate
                await evaluate(generation: gen, emitPosition: false)
            case .flushSuggested:
                await reloadAtCurrentPosition(generation: gen)
            case .cancelled:
                await reloadAtCurrentPosition(generation: gen)
            case .failed(let error):
                await outputFailed(error, generation: gen)
            }
        } catch let error as HSError {
            guard gen == generation else { return }
            await outputFailed(error, generation: gen)
        } catch {
            guard gen == generation else { return }
            await outputFailed(.invalid(detail: "The audio output failed."), generation: gen)
        }
    }

    /// Notes that the decoder reached the end and updates the duration.
    private func decoderDidFinish(generation gen: Int) async {
        guard gen == generation else { return }
        decoderFinished = true
        if !durationEmitted {
            durationEmitted = true
            let total = segmentStart + queuedSeconds
            durationSeconds = total
            emit(.duration(total))
        }
        await evaluate(generation: gen, emitPosition: false)
    }

    /// Emits position events and drives start, starvation and end transitions.
    private func evaluate(generation gen: Int, emitPosition: Bool) async {
        guard gen == generation, item != nil, !failed, !finished else { return }
        let startedBefore = started
        let current = await output.currentTime()
        guard gen == generation, item != nil, !failed, !finished else { return }
        let rawSeconds = current.seconds
        let now = rawSeconds.isFinite ? max(0, rawSeconds) : 0
        if now >= 5 {
            outputRestarted = false
        }
        if emitPosition {
            let songPosition = segmentStart + now
            emit(.position(songPosition, received: receivedSeconds()))
        }
        if intentToPlay {
            if !started {
                if queuedSeconds >= 0.5 || decoderFinished {
                    started = true
                    starved = false
                    clockRunning = true
                    await output.setRate(1, at: .zero)
                    guard gen == generation, !failed, !finished else { return }
                    emit(.playing)
                }
            } else if starved {
                if queuedSeconds - now >= 0.5 || decoderFinished {
                    starved = false
                    clockRunning = true
                    await output.setRate(1, at: current)
                    guard gen == generation, !failed, !finished else { return }
                    emit(.playing)
                }
            } else if clockRunning && !decoderFinished && queuedSeconds > 0
                && now >= queuedSeconds - 0.1 {
                starved = true
                clockRunning = false
                let freeze = CMTimeMinimum(
                    current,
                    CMTime(seconds: queuedSeconds, preferredTimescale: 90_000)
                )
                await output.setRate(0, at: freeze)
                guard gen == generation, !failed, !finished else { return }
                emit(.buffering)
            }
        }
        if intentToPlay && started && decoderFinished && !finished {
            if queuedSeconds == 0 || (startedBefore && now >= queuedSeconds - 0.02) {
                finished = true
                clockRunning = false
                await output.setRate(0, at: current)
                guard gen == generation else { return }
                tickerTask?.cancel()
                tickerTask = nil
                emit(.ended)
            }
        }
    }

    /// Runs the periodic ticker for position events and timer-driven transitions.
    private func runTicker(generation gen: Int) async {
        while !Task.isCancelled {
            do {
                try await clock.sleep(for: 0.25)
            } catch {
                return
            }
            guard gen == generation, !finished, !failed else { return }
            await evaluate(generation: gen, emitPosition: true)
        }
    }

    /// The received extent in song seconds for a linear source.
    private func receivedSeconds() -> TimeInterval? {
        guard let item, let source, !item.source.isRandomAccess else { return nil }
        let consumed = progress?.bytesConsumed ?? 0
        let frames = progress?.decodedFrames ?? 0
        guard consumed > 0, sampleRate > 0, frames > 0 else {
            return source.isComplete ? durationSeconds : nil
        }
        let decodedSeconds = Double(frames) / sampleRate
        let estimate = item.timeBase + decodedSeconds * Double(source.receivedBytes) / Double(consumed)
        if source.isComplete {
            return durationSeconds ?? estimate
        }
        if let total = durationSeconds {
            return min(total, estimate)
        }
        return estimate
    }

    // MARK: - Seeking and recovery

    /// Performs a seek, restarting the decoder at the reached position.
    private func seekInternal(to position: TimeInterval) async -> Bool {
        guard let item, let currentSource = source, item.source === currentSource, !failed else {
            return false
        }
        let targetOffset = position - item.timeBase
        if targetOffset < -0.001 {
            return false
        }
        let target = max(0, targetOffset)
        if item.source.isRandomAccess {
            if let duration = sourceDuration, target > duration + 0.05 {
                return false
            }
        } else if !item.source.isComplete {
            let consumed = progress?.bytesConsumed ?? 0
            let frames = progress?.decodedFrames ?? 0
            guard consumed > 0, sampleRate > 0, frames > 0 else { return false }
            let decodedSeconds = Double(frames) / sampleRate
            let estimate = decodedSeconds * Double(item.source.receivedBytes) / Double(consumed) * 0.95
            guard target <= estimate else { return false }
        }
        await restartDecoder(at: target)
        return true
    }

    /// Seeks to the output clock's current position after a flush.
    private func reloadAtCurrentPosition(generation gen: Int) async {
        guard gen == generation, item != nil, !failed, !finished else { return }
        let current = await output.currentTime()
        guard gen == generation, let item, !failed, !finished else { return }
        let seconds = current.seconds
        let now = seconds.isFinite ? max(0, seconds) : 0
        await restartDecoder(at: max(0, segmentStart + now - item.timeBase))
    }

    /// Flushes the output and restarts decoding at a source-relative offset.
    private func restartDecoder(at targetOffset: TimeInterval) async {
        guard let item, let source else { return }
        generation += 1
        let gen = generation
        pumpTask?.cancel()
        pumpTask = nil
        tickerTask?.cancel()
        tickerTask = nil
        queue?.cancel()
        queue = nil
        source.wakeReaders()
        started = false
        starved = false
        clockRunning = false
        finished = false
        decoderFinished = false
        queuedFrames = 0
        queuedSeconds = 0
        segmentStart = item.timeBase + targetOffset
        let queue = ChunkQueue()
        self.queue = queue
        let progress = DecoderProgress()
        self.progress = progress
        await output.flush()
        await output.setRate(0, at: .zero)
        guard gen == generation else { return }
        if intentToPlay {
            emit(.buffering)
        } else {
            emit(.paused)
        }
        startDecoder(source: source, startOffset: targetOffset, queue: queue, progress: progress, generation: gen)
    }

    /// Reacts to an unsolicited output event.
    private func handleOutputEvent(_ event: PCMOutputEvent) async {
        guard item != nil, !failed, !finished else { return }
        switch event {
        case .wasFlushedAutomatically, .outputConfigurationChanged:
            await reloadAtCurrentPosition(generation: generation)
        case .failed(let error):
            await outputFailed(error, generation: generation)
        }
    }

    /// Emits an engine event for the current item token.
    private func emit(_ kind: EngineEvent.Kind) {
        relay.yield(EngineEvent(token: currentToken, kind: kind))
    }
}

/// The app's audio engine: decodes sources on a dedicated thread and renders
/// them through an `AVSampleBufferRenderSynchronizer`.
public final class SampleBufferEngine: AudioEngine, Sendable {
    private let relay: EventRelay<EngineEvent>
    private let core: EngineCore

    /// Creates the engine with the system sample-buffer output.
    public convenience init() {
        self.init(output: SampleBufferOutput(), clock: SystemTiming())
    }

    /// Creates the engine around a custom output and clock.
    init(output: any PCMOutput, clock: any HSTiming) {
        let relay = EventRelay<EngineEvent>()
        self.relay = relay
        core = EngineCore(output: output, clock: clock, relay: relay)
    }

    /// Returns a fresh event stream for the caller.
    public func events() -> AsyncStream<EngineEvent> {
        relay.stream()
    }

    /// Loads an item and starts it at a song position, playing or paused.
    public func load(_ item: EngineItem, at position: TimeInterval, playing: Bool) async {
        await core.load(item, at: position, playing: playing)
    }

    /// Resumes playback.
    public func play() async {
        await core.play()
    }

    /// Pauses playback.
    public func pause() async {
        await core.pause()
    }

    /// Seeks to a song position; returns false when the position is not in the source.
    public func seek(to position: TimeInterval) async -> Bool {
        await core.seek(to: position)
    }

    /// Stops playback and releases the loaded item.
    public func stop() async {
        await core.stop()
    }

    /// Stops playback and recreates the output after media services restarted.
    public func reset() async {
        await core.reset()
    }
}

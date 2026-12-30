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
    ///
    /// The metadata goes to the waiting consumer when there is one, and is kept
    /// for the next read otherwise, never both.
    func pushMetadata(format: PCMFormat, duration: TimeInterval?) -> Bool {
        let metadata = PCMChunkMetadata(format: format, duration: duration)
        condition.lock()
        if cancelled {
            condition.unlock()
            return false
        }
        let waiting = waiter
        if waiting != nil {
            waiter = nil
            condition.unlock()
            waiting?.resume(returning: .metadata(metadata))
        } else {
            pendingMetadata = metadata
            condition.unlock()
        }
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
    func takePendingEvent() -> ChunkQueueEvent? {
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

/// One song decoded for the engine's output timeline.
///
/// A track owns its decode thread, the queue between that thread and the pump,
/// and how many of its frames were queued to the output already.
final class Track {
    /// The item handed to the engine.
    let item: EngineItem
    /// The queue carrying the decoder's events and chunks.
    let queue: ChunkQueue
    /// How far the decoder has read and produced, for growing streams.
    let progress: DecoderProgress
    /// The source-relative position the decoder started at.
    let startOffset: TimeInterval
    /// Events taken from the queue early, to be handled before the queue's own.
    var head: [ChunkQueueEvent] = []
    /// The PCM layout the decoder reported.
    var format: PCMFormat?
    /// The source duration the decoder reported, when known.
    var sourceDuration: TimeInterval?
    /// How many frames of this track are queued to the output.
    var queuedFrames: Int64 = 0
    /// Whether the decoder reached its end and every chunk is queued.
    var isFinished = false
    /// The decoder's failure, kept until the song is heard.
    var failure: HSError?
    /// Whether the track left the timeline; answers that arrive later are ignored.
    var isDropped = false

    /// Creates a track around an item and its decoder's queue.
    ///
    /// - Parameters:
    ///   - item: The item to decode.
    ///   - queue: The queue from the decode thread.
    ///   - progress: The decoder's byte and frame counters.
    ///   - startOffset: The source-relative offset the decoder started at.
    init(item: EngineItem, queue: ChunkQueue, progress: DecoderProgress, startOffset: TimeInterval) {
        self.item = item
        self.queue = queue
        self.progress = progress
        self.startOffset = startOffset
    }

    /// Takes the track off the timeline and stops its decoder.
    ///
    /// - Parameter closesSource: Whether nothing reads the source again.
    func drop(closesSource: Bool) {
        isDropped = true
        queue.cancel()
        if closesSource {
            item.source.close()
        } else {
            item.source.wakeReaders()
        }
    }
}

/// The actor owning playback state, the songs on the output timeline, the decode
/// threads and the output.
actor EngineCore {
    /// One song on the output timeline.
    private struct Segment {
        /// The decoded song.
        let track: Track
        /// The timeline time where the song's first frame plays.
        let start: CMTime
        /// The song position at `start`.
        let songStart: TimeInterval
    }

    /// A better file of the heard song, decoded beside it until it can take over.
    private struct Replacement {
        /// The better file; its decoded audio collects in the track's `head`.
        let track: Track
        /// What to add to a position in the heard file to get the same moment in the better one.
        let shift: TimeInterval
        /// How many decoded frames were thrown away, because the heard file had passed them.
        var skippedFrames: Int64 = 0
        /// Whether the decoder reached the end of the file.
        var isDecoded = false
    }

    /// The length of the fades where a better file takes over, in seconds.
    private static let joinFade: TimeInterval = 0.01
    /// How much decoded audio a better file needs before it takes over, in seconds.
    private static let joinLead: TimeInterval = 0.5

    private let output: any PCMOutput
    private let clock: any HSTiming
    private let relay: EventRelay<EngineEvent>
    private let builder = SampleBufferBuilder()

    /// The songs on the timeline; the first is the one heard now.
    private var segments: [Segment] = []
    /// The track whose chunks are being queued to the output.
    private var writing: Track?
    /// The track prepared to follow, whose audio is not on the timeline yet.
    private var next: Track?
    /// The better file that has not taken over yet.
    private var replacement: Replacement?
    /// The shift of a better file whose audio is on the timeline but not heard yet.
    private var queuedShift: TimeInterval?
    /// The timeline time just after the last queued frame.
    private var timelineEnd: CMTime = .zero
    private var pumpTask: Task<Void, Never>?
    private var pumpSeed = 0
    private var tickerTask: Task<Void, Never>?
    private var outputTask: Task<Void, Never>?

    private var generation = 0
    private var currentToken = 0
    private var intentToPlay = false
    private var started = false
    private var starved = false
    private var clockRunning = false
    private var finished = false
    private var failed = false
    private var outputRestarted = false
    private var durationEmitted = false
    private var durationSeconds: TimeInterval?
    private var configurationReload = false
    private var isRestarting = false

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
        teardown()
        let gen = generation
        currentToken = item.token
        let offset = max(0, position)
        intentToPlay = playing
        resetSongState()
        let track = makeTrack(item: item, startOffset: offset)
        segments = [Segment(track: track, start: .zero, songStart: item.timeBase + offset)]
        writing = track
        timelineEnd = .zero
        await output.flush()
        await output.setRate(0, at: .zero)
        guard gen == generation else { return }
        if playing {
            emit(.buffering)
        } else {
            emit(.paused)
        }
        startTicker(generation: gen)
        ensurePump(generation: gen)
    }

    /// Resumes playback.
    func play() async {
        guard !segments.isEmpty, !failed, !finished else { return }
        if intentToPlay && clockRunning {
            return
        }
        intentToPlay = true
        if started && !starved && !clockRunning {
            let current = await output.currentTime()
            guard !segments.isEmpty, !failed, !finished else { return }
            clockRunning = true
            await output.setRate(1, at: current)
            guard !segments.isEmpty, !failed, !finished else { return }
            emit(.playing)
        } else {
            let gen = generation
            await evaluate(generation: gen, emitPosition: false)
            guard gen == generation, !segments.isEmpty, intentToPlay, !clockRunning, !finished, !failed else {
                return
            }
            emit(.buffering)
        }
    }

    /// Pauses playback.
    func pause() async {
        guard !segments.isEmpty, !failed, !finished else { return }
        if !intentToPlay && !clockRunning {
            return
        }
        intentToPlay = false
        if clockRunning {
            let current = await output.currentTime()
            guard !segments.isEmpty else { return }
            clockRunning = false
            await output.setRate(0, at: current)
            guard !segments.isEmpty else { return }
        }
        emit(.paused)
    }

    /// Seeks to a song position; returns false when the token is not the heard
    /// song's or the source cannot reach the position.
    func seek(to position: TimeInterval, token: Int) async -> Bool {
        let gen = generation
        await advanceIfNeeded(generation: gen)
        guard gen == generation, let segment = segments.first, segment.track.item.token == token,
              !failed else { return false }
        let item = segment.track.item
        let targetOffset = position - item.timeBase
        refreshReplacement()
        if let better = takingOver {
            // The restart moves over to the better file at the same moment of the song, shifted by the alignment.
            let betterPosition = position + better.shift - better.track.item.timeBase
            if let duration = better.track.sourceDuration, betterPosition > duration + 0.05 {
                return false
            }
            await restartDecoder(at: targetOffset, generation: gen)
            return true
        }
        if targetOffset < -0.001 {
            return false
        }
        let target = max(0, targetOffset)
        if item.source.isRandomAccess {
            if let duration = segment.track.sourceDuration, target > duration + 0.05 {
                return false
            }
        } else if !item.source.isComplete {
            let consumed = segment.track.progress.bytesConsumed
            let frames = segment.track.progress.decodedFrames
            guard let rate = segment.track.format?.sampleRate, rate > 0, consumed > 0, frames > 0 else {
                return false
            }
            let decodedSeconds = Double(frames) / rate
            let estimate = decodedSeconds * Double(item.source.receivedBytes) / Double(consumed) * 0.95
            guard target <= estimate else { return false }
        }
        await restartDecoder(at: target, generation: gen)
        return true
    }

    /// Prepares the item that follows the loaded one without a gap, or removes it.
    ///
    /// - Parameter item: The next song, or nil to remove the prepared one.
    func setNext(_ item: EngineItem?) async {
        guard !failed, !finished, !segments.isEmpty else {
            item?.source.close()
            return
        }
        let gen = generation
        await advanceIfNeeded(generation: gen)
        guard gen == generation, !failed, !finished, !segments.isEmpty else {
            item?.source.close()
            return
        }
        if queuedNextIndex != nil {
            await dropQueuedNext(generation: gen)
            guard gen == generation, !failed, !finished, !segments.isEmpty else {
                item?.source.close()
                return
            }
        }
        if let pending = next {
            next = nil
            pending.isDropped = true
            pending.queue.cancel()
            pending.item.source.close()
        }
        if let item {
            next = makeTrack(item: item, startOffset: 0)
            ensurePump(generation: gen)
        }
    }

    /// Decodes a better file of the heard song beside it, so the pump can move over to it.
    ///
    /// - Parameters:
    ///   - item: The better file, with the heard song's token.
    ///   - shift: What to add to a position in the heard file to get the same moment in the better one.
    func replaceCurrent(with item: EngineItem, shift: TimeInterval) async {
        await advanceIfNeeded(generation: generation)
        guard !failed, !finished, queuedShift == nil, let heard = segments.first,
              heard.track.item.token == item.token, writing === heard.track, !heard.track.isFinished else {
            item.source.close()
            return
        }
        dropReplacement()
        // A second ahead, so the decoder is there before the heard file is.
        let position = heard.songStart + queuedSeconds(of: heard) + shift + 1
        replacement = Replacement(
            track: makeTrack(item: item, startOffset: max(0, position - item.timeBase)),
            shift: shift
        )
    }

    /// Stops playback and releases every item.
    func stop() async {
        teardown()
        started = false
        starved = false
        clockRunning = false
        finished = false
        failed = false
        intentToPlay = false
        await output.flush()
        await output.setRate(0, at: .zero)
    }

    /// Stops playback and recreates the output after media services restarted.
    func reset() async {
        await stop()
        await output.rebuild()
    }

    // MARK: - Lifecycle helpers

    /// Clears the playback flags that belong to one song.
    private func resetSongState() {
        started = false
        starved = false
        clockRunning = false
        finished = false
        failed = false
        outputRestarted = false
        durationEmitted = false
        durationSeconds = nil
        configurationReload = false
    }

    /// Invalidates current tasks, drops every track and closes their sources.
    private func teardown() {
        generation += 1
        stopPump()
        tickerTask?.cancel()
        tickerTask = nil
        for segment in segments {
            segment.track.drop(closesSource: true)
        }
        next?.drop(closesSource: true)
        dropReplacement()
        segments = []
        writing = nil
        next = nil
        queuedShift = nil
        timelineEnd = .zero
        isRestarting = false
        builder.reset()
    }

    /// Stops the pump task, so a new pump can start afterwards.
    private func stopPump() {
        pumpSeed += 1
        pumpTask?.cancel()
        pumpTask = nil
    }

    /// Creates a track and starts its decode thread.
    private func makeTrack(item: EngineItem, startOffset: TimeInterval) -> Track {
        let queue = ChunkQueue()
        let progress = DecoderProgress()
        let track = Track(item: item, queue: queue, progress: progress, startOffset: startOffset)
        let source = item.source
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
        return track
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

    /// Starts the periodic ticker for position events and timer-driven transitions.
    private func startTicker(generation gen: Int) {
        tickerTask?.cancel()
        tickerTask = Task { [weak self] in
            await self?.runTicker(generation: gen)
        }
    }

    /// Starts the pump task when it is not running.
    private func ensurePump(generation gen: Int) {
        guard pumpTask == nil, !isRestarting else { return }
        pumpSeed += 1
        let seed = pumpSeed
        pumpTask = Task { [weak self] in
            await self?.pump(seed: seed, generation: gen)
        }
    }

    // MARK: - Pump and ticker

    /// Drains the writing track's chunks into the output, then the next track, until there is nothing to write.
    private func pump(seed: Int, generation gen: Int) async {
        defer {
            if seed == pumpSeed {
                pumpTask = nil
            }
        }
        while true {
            guard gen == generation, seed == pumpSeed, !failed, !finished, let track = writing else {
                return
            }
            if track.isFinished {
                guard let pending = next else { return }
                let begun = await beginNext(pending, seed: seed, generation: gen)
                guard gen == generation, seed == pumpSeed, !failed, !finished else { return }
                if begun {
                    continue
                }
                if next == nil {
                    return
                }
                continue
            }
            let event = track.head.isEmpty ? await track.queue.next() : track.head.removeFirst()
            guard gen == generation, seed == pumpSeed, writing === track, !track.isDropped else {
                return
            }
            switch event {
            case .metadata(let metadata):
                apply(metadata, to: track)
            case .chunk(let chunk):
                if await !joinReplacement(at: chunk, of: track, generation: gen) {
                    await enqueue(chunk, of: track, generation: gen)
                }
            case .finished:
                track.isFinished = true
                await trackDidFinish(track, generation: gen)
            case .failed(let error):
                await trackFailed(error, track, generation: gen)
            case .cancelled:
                return
            }
            guard seed == pumpSeed else { return }
        }
    }

    /// Waits for the first chunk of the next track and puts its segment on the timeline.
    ///
    /// - Parameters:
    ///   - track: The prepared next track.
    ///   - seed: The pump's seed; a newer pump stops this one.
    ///   - gen: The generation that owns the pump.
    /// - Returns: True when the song's first chunk was handled; false when the track was
    ///   dropped or failed before it had audio.
    private func beginNext(_ track: Track, seed: Int, generation gen: Int) async -> Bool {
        while true {
            guard gen == generation, seed == pumpSeed, next === track, !track.isDropped else {
                return false
            }
            let event = await track.queue.next()
            guard gen == generation, seed == pumpSeed, next === track, !track.isDropped else {
                return false
            }
            switch event {
            case .metadata(let metadata):
                apply(metadata, to: track)
            case .chunk(let chunk):
                next = nil
                writing = track
                segments.append(
                    Segment(track: track, start: timelineEnd, songStart: track.item.timeBase)
                )
                await enqueue(chunk, of: track, generation: gen)
                return true
            case .finished:
                next = nil
                writing = track
                track.isFinished = true
                segments.append(
                    Segment(track: track, start: timelineEnd, songStart: track.item.timeBase)
                )
                return true
            case .failed(let error):
                next = nil
                await trackFailed(error, track, generation: gen)
                return false
            case .cancelled:
                return false
            }
        }
    }

    /// Stores a track's decoder metadata and reports the heard song's duration once it is known.
    private func apply(_ metadata: PCMChunkMetadata, to track: Track) {
        track.format = metadata.format
        if let duration = metadata.duration {
            track.sourceDuration = duration
        }
        if segments.first?.track === track {
            emitHeardDuration()
        }
    }

    /// Emits the heard song's duration once its decoder metadata has arrived.
    private func emitHeardDuration() {
        guard !durationEmitted, let segment = segments.first,
              let sourceDuration = segment.track.sourceDuration else { return }
        durationEmitted = true
        let total = segment.track.item.timeBase + sourceDuration
        durationSeconds = total
        emit(.duration(total))
    }

    /// Builds a sample buffer for one chunk and enqueues it at the track's place on the timeline.
    private func enqueue(_ chunk: PCMChunk, of track: Track, generation gen: Int) async {
        guard gen == generation, !track.isDropped, !failed, !finished else { return }
        guard let index = segments.firstIndex(where: { $0.track === track }) else { return }
        let format = PCMFormat(sampleRate: chunk.sampleRate, channels: chunk.channels)
        if track.format != format {
            track.format = format
        }
        let timescale = CMTimeScale(chunk.sampleRate.rounded())
        guard timescale > 0 else {
            await trackFailed(.decoding, track, generation: gen)
            return
        }
        let timestamp = CMTimeAdd(
            segments[index].start,
            CMTime(value: CMTimeValue(track.queuedFrames), timescale: timescale)
        )
        do {
            let buffer = try builder.makeReadyBuffer(
                data: chunk.data,
                frameCount: chunk.frameCount,
                format: format,
                presentationTimeStamp: timestamp
            )
            let result = await output.enqueue(buffer)
            guard gen == generation, !track.isDropped, !failed else { return }
            guard let current = segments.firstIndex(where: { $0.track === track }) else { return }
            let heard = current == 0
            switch result {
            case .enqueued:
                recordQueued(chunk, of: track, at: timestamp)
                await evaluate(generation: gen, emitPosition: false)
            case .flushSuggested(let reasons):
                let autoFlushed = reasons.contains { reason in
                    if case .wasFlushedAutomatically = reason { return true }
                    return false
                }
                let configurationChanged = reasons.contains { reason in
                    if case .outputConfigurationChanged = reason { return true }
                    return false
                }
                if heard || autoFlushed {
                    await reloadAtCurrentPosition(generation: gen)
                } else {
                    recordQueued(chunk, of: track, at: timestamp)
                    if configurationChanged {
                        configurationReload = true
                    }
                    await evaluate(generation: gen, emitPosition: false)
                }
            case .cancelled:
                await reloadAtCurrentPosition(generation: gen)
            case .failed(let error):
                await outputFailed(error, generation: gen)
            }
        } catch let error as HSError {
            guard gen == generation, !track.isDropped else { return }
            await outputFailed(error, generation: gen)
        } catch {
            guard gen == generation, !track.isDropped else { return }
            await outputFailed(.invalid(detail: "The audio output failed."), generation: gen)
        }
    }

    /// Records one queued chunk on its track and on the timeline end.
    private func recordQueued(_ chunk: PCMChunk, of track: Track, at timestamp: CMTime) {
        let timescale = CMTimeScale(chunk.sampleRate.rounded())
        track.queuedFrames += Int64(chunk.frameCount)
        let end = CMTimeAdd(
            timestamp,
            CMTime(value: CMTimeValue(chunk.frameCount), timescale: timescale)
        )
        if CMTimeCompare(end, timelineEnd) > 0 {
            timelineEnd = end
        }
    }

    /// Notes that a track's decoder reached its end and every chunk is queued.
    private func trackDidFinish(_ track: Track, generation gen: Int) async {
        guard gen == generation else { return }
        if segments.first?.track === track {
            // Everything is queued, so nothing is left to replace.
            dropReplacement()
            if !durationEmitted, let segment = segments.first {
                durationEmitted = true
                let total = segment.songStart + queuedSeconds(of: segment)
                durationSeconds = total
                emit(.duration(total))
            }
            await evaluate(generation: gen, emitPosition: false)
        }
    }

    /// Handles a decoder failure: the heard song fails, a later song keeps its
    /// failure until it is heard or is dropped when it has no audio queued.
    private func trackFailed(_ error: HSError, _ track: Track, generation gen: Int) async {
        track.isFinished = true
        if segments.first?.track === track {
            await fail(error, generation: gen)
            return
        }
        if let index = segments.firstIndex(where: { $0.track === track }) {
            if track.queuedFrames > 0 {
                track.failure = error
                return
            }
            segments.remove(at: index)
        }
        if next === track {
            next = nil
        }
        track.isDropped = true
        track.item.source.close()
        if writing === track {
            writing = segments.last?.track
        }
        relay.yield(EngineEvent(token: track.item.token, kind: .failed(error)))
    }

    /// The queued audio of one segment, in seconds.
    private func queuedSeconds(of segment: Segment) -> TimeInterval {
        let seconds = CMTimeSubtract(segmentEnd(segment), segment.start).seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    /// Where one segment's queued audio ends on the timeline.
    private func segmentEnd(_ segment: Segment) -> CMTime {
        guard let index = segments.firstIndex(where: { $0.track === segment.track }) else {
            return segment.start
        }
        if index + 1 < segments.count {
            return CMTimeMinimum(segments[index + 1].start, timelineEnd)
        }
        return CMTimeMaximum(timelineEnd, segment.start)
    }

    /// Emits position events and drives the advance, start, starvation and end transitions.
    private func evaluate(generation gen: Int, emitPosition: Bool) async {
        guard gen == generation, !segments.isEmpty, !failed, !finished else { return }
        if await advanceIfNeeded(generation: gen) {
            guard gen == generation, !segments.isEmpty, !failed, !finished else { return }
        }
        let startedBefore = started
        let current = await output.currentTime()
        guard gen == generation, let segment = segments.first, !failed, !finished else { return }
        let now = current.seconds.isFinite ? max(0, current.seconds) : 0
        if now >= 5 {
            outputRestarted = false
        }
        if emitPosition {
            let songPosition = segment.songStart + elapsed(current, since: segment.start)
            emit(.position(songPosition, received: receivedSeconds()))
        }
        let end = timelineEnd.seconds
        let writingDone = writing?.isFinished ?? true
        if intentToPlay {
            if !started {
                if end >= 0.5 || writingDone {
                    started = true
                    starved = false
                    clockRunning = true
                    await output.setRate(1, at: .zero)
                    guard gen == generation, !failed, !finished else { return }
                    emit(.playing)
                }
            } else if starved {
                if end - now >= 0.5 || writingDone {
                    starved = false
                    clockRunning = true
                    await output.setRate(1, at: current)
                    guard gen == generation, !failed, !finished else { return }
                    emit(.playing)
                }
            } else if clockRunning && !writingDone && end > 0 && now >= end - 0.1 {
                starved = true
                clockRunning = false
                let freeze = CMTimeMinimum(current, timelineEnd)
                await output.setRate(0, at: freeze)
                guard gen == generation, !failed, !finished else { return }
                emit(.buffering)
            }
        }
        if intentToPlay && started && writingDone && !finished {
            if CMTimeCompare(timelineEnd, .zero) <= 0 || (startedBefore && now >= end - 0.02) {
                finished = true
                clockRunning = false
                await output.setRate(0, at: current)
                guard gen == generation else { return }
                tickerTask?.cancel()
                tickerTask = nil
                dropNextWithoutAudio()
                dropReplacement()
                emit(.ended)
            }
        }
    }

    /// Drops the prepared next track when the heard song ended before its first chunk arrived.
    private func dropNextWithoutAudio() {
        guard let pending = next else { return }
        next = nil
        pending.isDropped = true
        pending.queue.cancel()
        pending.item.source.close()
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
        guard let segment = segments.first else { return nil }
        let track = segment.track
        let item = track.item
        guard !item.source.isRandomAccess else { return nil }
        let consumed = track.progress.bytesConsumed
        let frames = track.progress.decodedFrames
        guard consumed > 0, let rate = track.format?.sampleRate, rate > 0, frames > 0 else {
            return item.source.isComplete ? durationSeconds : nil
        }
        let decodedSeconds = Double(frames) / rate
        let estimate = item.timeBase + decodedSeconds * Double(item.source.receivedBytes) / Double(consumed)
        if item.source.isComplete {
            return durationSeconds ?? estimate
        }
        if let total = durationSeconds {
            return min(total, estimate)
        }
        return estimate
    }

    // MARK: - Replacing the heard file

    /// The better file that takes over at the next restart, with its shift.
    ///
    /// A replacement still waiting for its first audio does not take over; a restart starts it again beside
    /// the restarted song.
    private var takingOver: (track: Track, shift: TimeInterval)? {
        if let queuedShift, segments.count > 1 {
            return (segments[1].track, queuedShift)
        }
        guard let replacement, Self.hasAudio(replacement.track) else { return nil }
        return (replacement.track, replacement.shift)
    }

    /// Whether a track holds decoded audio.
    private static func hasAudio(_ track: Track) -> Bool {
        track.head.contains { event in
            if case .chunk = event { return true }
            return false
        }
    }

    /// Drops a better file that has not taken over.
    private func dropReplacement() {
        replacement?.track.drop(closesSource: true)
        replacement = nil
    }

    /// Moves the timeline over to the better file at a chunk of the heard one, when enough of it is decoded.
    ///
    /// The heard file fades out over the first frames of the chunk. The better file follows with the exact
    /// sample that belongs there, fading in.
    ///
    /// - Parameters:
    ///   - chunk: The heard file's next chunk.
    ///   - track: The track the chunk belongs to.
    ///   - gen: The generation that owns the pump.
    /// - Returns: True when the chunk was handled here; false when it should be queued as usual.
    private func joinReplacement(at chunk: PCMChunk, of track: Track, generation gen: Int) async -> Bool {
        guard let pending = replacement, let segment = segments.first, segment.track === track else { return false }
        let fadeFrames = Int((chunk.sampleRate * Self.joinFade).rounded())
        guard fadeFrames > 0, chunk.frameCount >= fadeFrames else { return false }
        let queuedFrames = track.queuedFrames + Int64(fadeFrames)
        let better = pending.track
        let target = segment.songStart + Double(queuedFrames) / chunk.sampleRate + pending.shift
            - better.item.timeBase
        guard replacementIsReady(at: target), let skippedFrames = replacement?.skippedFrames,
              case .chunk(let first)? = better.head.first else { return false }

        let decodedStart = better.startOffset + Double(skippedFrames) / first.sampleRate
        let cut = min(max(0, Int(((target - decodedStart) * first.sampleRate).rounded())), first.frameCount - 1)
        better.head[0] = .chunk(first.frames(cut..<first.frameCount))
        fadeIn(better)

        let start = CMTimeAdd(
            segment.start,
            CMTime(value: CMTimeValue(queuedFrames), timescale: CMTimeScale(chunk.sampleRate.rounded()))
        )
        let songStart = better.item.timeBase + decodedStart + Double(cut) / first.sampleRate
        replacement = nil
        queuedShift = pending.shift
        segments.append(Segment(track: better, start: start, songStart: songStart))
        writing = better
        track.isFinished = true
        track.queue.cancel()
        track.item.source.wakeReaders()
        let tail = chunk.frames(0..<fadeFrames).faded(from: 0, length: fadeFrames, rising: false)
        await enqueue(tail, of: track, generation: gen)
        return true
    }

    /// Reads what the better file has decoded so far without waiting, and drops it when it failed.
    private func refreshReplacement() {
        guard let pending = replacement else { return }
        let track = pending.track
        while let event = track.queue.takePendingEvent() {
            switch event {
            case .metadata(let metadata):
                apply(metadata, to: track)
            case .chunk(let chunk):
                track.format = PCMFormat(sampleRate: chunk.sampleRate, channels: chunk.channels)
                track.head.append(event)
            case .finished:
                track.head.append(event)
                replacement?.isDecoded = true
                return
            case .failed, .cancelled:
                dropReplacement()
                return
            }
        }
    }

    /// Collects decoded audio of the better file without waiting, and throws away what was passed already.
    ///
    /// - Parameter target: The source-relative position where the better file would take over.
    /// - Returns: True when it can take over there.
    private func replacementIsReady(at target: TimeInterval) -> Bool {
        refreshReplacement()
        guard let pending = replacement, let rate = pending.track.format?.sampleRate, rate > 0 else { return false }
        let track = pending.track
        var first = track.startOffset + Double(pending.skippedFrames) / rate
        while case .chunk(let chunk)? = track.head.first,
              first + (Double(chunk.frameCount) - 0.5) / rate <= target {
            track.head.removeFirst()
            replacement?.skippedFrames += Int64(chunk.frameCount)
            first += Double(chunk.frameCount) / rate
        }
        let frames = track.head.reduce(0) { sum, event in
            if case .chunk(let chunk) = event { return sum + chunk.frameCount }
            return sum
        }
        let isReached = first <= target + 0.5 / rate
        let available = first + Double(frames) / rate - max(first, target)
        if available >= Self.joinLead {
            return isReached
        }
        if pending.isDecoded, isReached {
            if available > Self.joinFade * 2 {
                return true
            }
            // The heard file passed the end of the better one.
            dropReplacement()
        }
        return false
    }

    /// Fades in the first decoded frames of a track.
    private func fadeIn(_ track: Track) {
        var faded = 0
        for index in track.head.indices {
            guard case .chunk(let chunk) = track.head[index] else { return }
            let length = Int((chunk.sampleRate * Self.joinFade).rounded())
            guard faded < length else { return }
            track.head[index] = .chunk(chunk.faded(from: faded, length: length, rising: true))
            faded += chunk.frameCount
        }
    }

    // MARK: - Advancing, seeking and recovery

    /// Drops the heard segment when the output clock has reached the next song.
    ///
    /// - Parameter gen: The generation that owns the caller.
    /// - Returns: True when the heard song changed.
    @discardableResult
    private func advanceIfNeeded(generation gen: Int) async -> Bool {
        guard gen == generation, segments.count > 1 else { return false }
        let now = await output.currentTime()
        guard gen == generation, segments.count > 1 else { return false }
        guard CMTimeCompare(now, segments[1].start) >= 0 else { return false }
        await advance(generation: gen)
        return true
    }

    /// Drops the heard segment and reports the song that is heard now.
    private func advance(generation gen: Int) async {
        guard segments.count > 1 else { return }
        let old = segments.removeFirst()
        old.track.item.source.close()
        let segment = segments[0]
        let isReplaced = segment.track.item.token == currentToken
        if isReplaced {
            queuedShift = nil
        }
        currentToken = segment.track.item.token
        durationEmitted = false
        durationSeconds = nil
        emit(isReplaced ? .replaced : .advanced)
        emitHeardDuration()
        let current = await output.currentTime()
        guard gen == generation, let heard = segments.first, !failed else { return }
        let songPosition = heard.songStart + elapsed(current, since: heard.start)
        emit(.position(songPosition, received: receivedSeconds()))
        if let failure = heard.track.failure {
            await fail(failure, generation: gen)
            return
        }
        if configurationReload {
            configurationReload = false
            await reloadAtCurrentPosition(generation: gen)
        }
    }

    /// The time since a timeline point, in seconds, never negative.
    private func elapsed(_ time: CMTime, since start: CMTime) -> TimeInterval {
        let seconds = CMTimeSubtract(time, start).seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    /// Stops the clock, reports the last position and fails the heard song.
    private func fail(_ error: HSError, generation gen: Int) async {
        guard gen == generation, !failed else { return }
        failed = true
        clockRunning = false
        tickerTask?.cancel()
        tickerTask = nil
        let current = await output.currentTime()
        guard gen == generation else { return }
        await output.setRate(0, at: current)
        guard gen == generation else { return }
        emit(.position(heardPosition(at: current), received: receivedSeconds()))
        emit(.failed(error))
    }

    /// The heard song's position at a timeline time, clamped to its queued audio.
    private func heardPosition(at time: CMTime) -> TimeInterval {
        guard let segment = segments.first else { return 0 }
        let limit = CMTimeSubtract(segmentEnd(segment), segment.start)
        let clamped = CMTimeMinimum(
            CMTimeMaximum(CMTimeSubtract(time, segment.start), .zero),
            CMTimeMaximum(limit, .zero)
        )
        return segment.songStart + clamped.seconds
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

    /// Seeks to the output clock's current position after a flush.
    private func reloadAtCurrentPosition(generation gen: Int) async {
        guard gen == generation, !segments.isEmpty, !failed, !finished else { return }
        if await advanceIfNeeded(generation: gen) {
            guard gen == generation, !segments.isEmpty, !failed, !finished else { return }
        }
        let current = await output.currentTime()
        guard gen == generation, let segment = segments.first, !failed, !finished else { return }
        await restartDecoder(
            at: max(0, segment.songStart - segment.track.item.timeBase + elapsed(current, since: segment.start)),
            generation: gen
        )
    }

    /// Flushes the output, restarts the heard song at a source-relative offset and
    /// prepares the next item again from its start.
    ///
    /// A better file that has not been heard yet takes over here, at the same moment of the song.
    ///
    /// The new tracks take over before the flush, so a pause, play, seek, stop or
    /// `setNext` that arrives while the output flushes still finds the song loaded.
    private func restartDecoder(at targetOffset: TimeInterval, generation gen: Int) async {
        guard gen == generation, let heardSegment = segments.first else { return }
        refreshReplacement()
        let heardItem = heardSegment.track.item
        let heardPosition = heardItem.timeBase + targetOffset
        let better = takingOver
        let waiting = better == nil ? replacement : nil
        let item = better?.track.item ?? heardItem
        var targetOffset = targetOffset
        if let better {
            targetOffset = max(0, heardPosition + better.shift - item.timeBase)
        }
        let pendingItem = queuedNextIndex.map { segments[$0].track.item } ?? next?.item
        generation += 1
        let newGen = generation
        isRestarting = true
        stopPump()
        tickerTask?.cancel()
        tickerTask = nil
        for segment in segments {
            segment.track.drop(closesSource: false)
        }
        next?.drop(closesSource: false)
        if let better {
            better.track.drop(closesSource: false)
            heardItem.source.close()
        }
        waiting?.track.drop(closesSource: false)
        replacement = nil
        queuedShift = nil
        started = false
        starved = false
        clockRunning = false
        finished = false
        durationEmitted = false
        durationSeconds = nil
        configurationReload = false
        builder.reset()
        let track = makeTrack(item: item, startOffset: targetOffset)
        segments = [Segment(track: track, start: .zero, songStart: item.timeBase + targetOffset)]
        writing = track
        next = nil
        timelineEnd = .zero
        if let pendingItem {
            next = makeTrack(item: pendingItem, startOffset: 0)
        }
        if let waiting {
            // The better file keeps decoding beside the restarted song, from a second ahead of its new place.
            let start = max(0, heardPosition + waiting.shift + 1 - waiting.track.item.timeBase)
            replacement = Replacement(
                track: makeTrack(item: waiting.track.item, startOffset: start),
                shift: waiting.shift
            )
        }
        await output.flush()
        guard newGen == generation else { return }
        await output.setRate(0, at: .zero)
        guard newGen == generation else { return }
        currentToken = item.token
        if better != nil {
            emit(.replaced)
        }
        if intentToPlay {
            emit(.buffering)
        } else {
            emit(.paused)
        }
        isRestarting = false
        startTicker(generation: newGen)
        ensurePump(generation: newGen)
    }

    /// The index of the next song's segment, when its audio is on the timeline; a better file of the heard song
    /// is not the next song.
    private var queuedNextIndex: Int? {
        segments.firstIndex { $0.track.item.token != segments[0].track.item.token }
    }

    /// Drops the queued audio of a next song that is not heard yet.
    private func dropQueuedNext(generation gen: Int) async {
        guard let index = queuedNextIndex else { return }
        let boundary = segments[index].start
        for segment in segments[index...] {
            segment.track.drop(closesSource: true)
        }
        segments.removeSubrange(index...)
        if let w = writing, w.isDropped {
            writing = segments.last?.track
        }
        timelineEnd = boundary
        configurationReload = false
        stopPump()
        let flushed = await output.flush(from: boundary)
        guard gen == generation else { return }
        if !flushed {
            await reloadAtCurrentPosition(generation: gen)
        }
    }

    /// Reacts to an unsolicited output event.
    private func handleOutputEvent(_ event: PCMOutputEvent) async {
        guard !segments.isEmpty, !failed, !finished else { return }
        switch event {
        case .wasFlushedAutomatically, .outputConfigurationChanged:
            await reloadAtCurrentPosition(generation: generation)
        case .failed(let error):
            await outputFailed(error, generation: generation)
        }
    }

    /// Emits an engine event for the heard song's token.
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

    /// Seeks a song position for one token; answers false when that token is not the heard song.
    public func seek(to position: TimeInterval, token: Int) async -> Bool {
        await core.seek(to: position, token: token)
    }

    /// Prepares the item that follows the loaded one without a gap, or removes it.
    public func setNext(_ item: EngineItem?) async {
        await core.setNext(item)
    }

    /// Moves the loaded song over to a better file while it plays.
    public func replaceCurrent(with item: EngineItem, shift: TimeInterval) async {
        await core.replaceCurrent(with: item, shift: shift)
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

// SPDX-License-Identifier: MPL-2.0
// EngineTests: SampleBufferEngine behavior with a fake PCM output and manual clock.
import CoreMedia
import Foundation
import HSModel
import HSPlayback
import HSTestSupport
import HSTransport
@testable import HSAudioEngine
import XCTest

/// Tests for the audio engine's clock, starvation, seeking and output events.
final class EngineTests: XCTestCase {
    /// Collects engine events for the lifetime of a test.
    private func startLog(for engine: SampleBufferEngine) -> (EventLog, Task<Void, Never>) {
        let log = EventLog()
        let events = engine.events()
        let task = Task {
            for await event in events {
                await log.append(event)
            }
        }
        return (log, task)
    }

    /// Starts and ends playback, starves at a gated source, then resumes.
    func testEngineStartsStarvesResumesAndEnds() async throws {
        let wav = try Fixtures.data("tone.wav")
        let dataOffset = 78
        let initialLimit = dataOffset + 88200
        let source = GatedSource(data: wav, initialLimit: initialLimit)
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(token: 7, source: source, contentType: "audio/wav", timeBase: 0)
        await engine.load(item, at: 0, playing: true)

        let started = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(started, "engine never started playing")
        await waitUntil { await output.totalQueuedSeconds >= 0.6 }
        try await Task.sleep(for: .milliseconds(150))
        let queued = await output.totalQueuedSeconds
        XCTAssertGreaterThanOrEqual(queued, 0.6)
        XCTAssertLessThanOrEqual(queued, 1.05)

        clock.advance(by: .seconds(max(0.1, queued - 0.05)))
        let buffering = await log.waitForKind(.buffering, occurrence: 2)
        XCTAssertNotNil(buffering, "engine never starved")
        let afterStarve = await output.setRateCalls
        XCTAssertEqual(afterStarve.count, 3)
        XCTAssertEqual(afterStarve.map(\.rate), [0, 1, 0])
        XCTAssertEqual(afterStarve[2].time, queued - 0.05, accuracy: 0.06)

        source.release(limit: wav.count)
        let resumed = await log.waitForKind(.playing, occurrence: 2)
        XCTAssertNotNil(resumed, "engine never resumed")
        let calls = await output.setRateCalls
        XCTAssertEqual(calls.count, 4)
        XCTAssertEqual(calls.map(\.rate), [0, 1, 0, 1])
        XCTAssertEqual(calls[0].time, 0, accuracy: 0.01)
        XCTAssertEqual(calls[1].time, 0, accuracy: 0.01)
        XCTAssertEqual(calls[3].time, calls[2].time, accuracy: 0.06)

        let durationEvent = await log.waitFor { event in
            if case .duration = event.kind { return true }
            return false
        }
        guard let durationEvent, case .duration(let duration) = durationEvent.kind else {
            XCTFail("no duration event")
            return
        }
        XCTAssertEqual(duration, 3.0, accuracy: 0.1)

        clock.advance(by: .seconds(2.6))
        let ended = await log.waitForKind(.ended)
        XCTAssertNotNil(ended, "engine never ended")
        let finalCalls = await output.setRateCalls
        XCTAssertEqual(finalCalls.last?.rate, 0)
        let flushes = await output.flushCount
        XCTAssertEqual(flushes, 1)
        let firstEnqueued = await output.enqueued.first
        XCTAssertEqual(firstEnqueued?.pts ?? -1, 0, accuracy: 0.0001)
        await engine.stop()
    }

    /// Pausing freezes the position, playing resumes it, and seeking repositions it.
    func testEnginePausePlaySeekAndEnd() async throws {
        let wav = try Fixtures.data("tone.wav")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(
            token: 11,
            source: DataByteSource(data: wav, isRandomAccess: true),
            contentType: "audio/wav",
            timeBase: 0
        )
        await engine.load(item, at: 0, playing: true)
        let playing1 = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing1)
        let durationEvent = await log.waitFor { event in
            if case .duration = event.kind { return true }
            return false
        }
        guard let durationEvent, case .duration(let duration) = durationEvent.kind else {
            XCTFail("no duration event")
            return
        }
        XCTAssertEqual(duration, 3.0, accuracy: 0.1)

        clock.advance(by: .seconds(0.5))
        let firstPosition = await log.waitForPosition(atLeast: 0.45)
        XCTAssertNotNil(firstPosition)
        if case .position(let value, let received)? = firstPosition?.kind {
            XCTAssertEqual(value, 0.5, accuracy: 0.05)
            XCTAssertNil(received)
        } else {
            XCTFail("expected position event")
        }
        let pausedPosition = await log.latestPosition()?.value ?? 0
        let positionCount = await log.count { event in
            if case .position = event.kind { return true }
            return false
        }

        await engine.pause()
        let paused = await log.waitForKind(.paused, occurrence: 1)
        XCTAssertNotNil(paused)
        clock.advance(by: .seconds(1.0))
        await waitUntil {
            let count = await log.count { event in
                if case .position = event.kind { return true }
                return false
            }
            return count > positionCount
        }
        let frozen = await log.latestPosition()?.value ?? -1
        XCTAssertEqual(frozen, pausedPosition, accuracy: 0.06)

        await engine.play()
        let playing2 = await log.waitForKind(.playing, occurrence: 2)
        XCTAssertNotNil(playing2)
        clock.advance(by: .seconds(0.25))
        let resumedPosition = await log.waitForPosition(atLeast: pausedPosition + 0.15)
        XCTAssertNotNil(resumedPosition)
        let afterResume = await log.latestPosition()?.value ?? -1
        XCTAssertEqual(afterResume, pausedPosition + 0.25, accuracy: 0.08)

        let seekOK = await engine.seek(to: 2.0, token: 11)
        XCTAssertTrue(seekOK)
        let playing3 = await log.waitForKind(.playing, occurrence: 3)
        XCTAssertNotNil(playing3, "engine never restarted after seek")
        clock.advance(by: .seconds(0.25))
        let seekedPosition = await log.waitForPosition(atLeast: 2.15)
        XCTAssertNotNil(seekedPosition)
        let afterSeek = await log.latestPosition()?.value ?? -1
        XCTAssertEqual(afterSeek, 2.25, accuracy: 0.1)
        let flushesAfterSeek = await output.flushCount
        XCTAssertEqual(flushesAfterSeek, 2)

        clock.advance(by: .seconds(1.0))
        let ended = await log.waitForKind(.ended)
        XCTAssertNotNil(ended, "engine never ended after seek")
        let beyond = await engine.seek(to: 5.0, token: 11)
        XCTAssertFalse(beyond)
        let negative = await engine.seek(to: -1.0, token: 11)
        XCTAssertFalse(negative)
        await engine.stop()
    }

    /// Seeking a completed linear source restarts decoding from the target.
    func testEngineLinearSeekRestartsFromTarget() async throws {
        let data = try Fixtures.data("piped-opus.ogg")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(
            token: 41,
            source: DataByteSource(data: data, isRandomAccess: false),
            contentType: "audio/ogg",
            timeBase: 0
        )
        await engine.load(item, at: 0, playing: true)
        let playing1 = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing1)
        let durationEvent = await log.waitFor { event in
            if case .duration = event.kind { return true }
            return false
        }
        guard let durationEvent, case .duration(let duration) = durationEvent.kind else {
            XCTFail("no duration event")
            return
        }
        XCTAssertEqual(duration, 3.0, accuracy: 0.1)

        let seekOK = await engine.seek(to: 1.5, token: 41)
        XCTAssertTrue(seekOK)
        let playing2 = await log.waitForKind(.playing, occurrence: 2)
        XCTAssertNotNil(playing2, "engine never restarted after linear seek")
        let flushes = await output.flushCount
        XCTAssertEqual(flushes, 2)

        await waitUntil { clock.pendingSleepers > 0 }
        clock.advance(by: .seconds(0.25))
        let position = await log.waitForPosition(atLeast: 1.6)
        XCTAssertNotNil(position)
        let latest = await log.latestPosition()?.value ?? -1
        XCTAssertEqual(latest, 1.75, accuracy: 0.1)

        // Decoding from the start up to the target can still be running: the engine then buffers and goes on, so time has to keep moving.
        let ended = await advanceClock(clock, until: { await log.count(where: { $0.kind == .ended }) >= 1 })
        XCTAssertTrue(ended, "engine never ended after linear seek")
        await engine.stop()
    }

    /// An auto-flush output event makes the engine refill from the current position.
    func testEngineRefillsAfterFlush() async throws {
        let wav = try Fixtures.data("tone.wav")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(
            token: 21,
            source: DataByteSource(data: wav, isRandomAccess: true),
            contentType: "audio/wav",
            timeBase: 0
        )
        await engine.load(item, at: 0, playing: true)
        let playing1 = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing1)
        clock.advance(by: .seconds(0.5))
        let first = await log.waitForPosition(atLeast: 0.45)
        XCTAssertNotNil(first)

        await output.emit(.wasFlushedAutomatically(at: CMTime(seconds: 0.5, preferredTimescale: 600)))
        let buffering = await log.waitForKind(.buffering, occurrence: 2)
        XCTAssertNotNil(buffering, "engine did not rebuffer after flush")
        let playing2 = await log.waitForKind(.playing, occurrence: 2)
        XCTAssertNotNil(playing2, "engine did not refill after flush")
        let flushes = await output.flushCount
        XCTAssertEqual(flushes, 2)
        let buffers = await output.enqueued
        let refilled = buffers.filter { $0.afterFlush == 2 }
        XCTAssertFalse(refilled.isEmpty)
        XCTAssertEqual(refilled.first?.pts ?? -1, 0, accuracy: 0.0001)

        clock.advance(by: .seconds(0.25))
        let position = await log.waitForPosition(atLeast: 0.7)
        XCTAssertNotNil(position)
        let latest = await log.latestPosition()?.value ?? -1
        XCTAssertEqual(latest, 0.75, accuracy: 0.1)
        await engine.stop()
    }

    /// Decoder errors surface on the engine, including unauthorized pass-through.
    func testEngineReportsDecoderFailures() async throws {
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let unauthorizedItem = EngineItem(
            token: 31,
            source: FailingSource(error: .unauthorized),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(unauthorizedItem, at: 0, playing: true)
        let unauthorized = await log.waitForKind(.failed(.unauthorized))
        XCTAssertNotNil(unauthorized, "unauthorized error did not pass through")
        XCTAssertEqual(unauthorized?.token, 31)

        let invalidItem = EngineItem(
            token: 32,
            source: DataByteSource(data: Data([0, 1, 2, 3]), isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(invalidItem, at: 0, playing: true)
        let decoding = await log.waitForKind(.failed(.decoding))
        XCTAssertNotNil(decoding, "invalid audio did not report a decoding failure")
        XCTAssertEqual(decoding?.token, 32)
        await engine.stop()
    }

    /// A decoder failure stops the output clock before reporting failure.
    func testDecoderFailureStopsClock() async throws {
        let wav = try Fixtures.data("tone.wav")
        let source = GatedSource(data: wav, initialLimit: 78 + 88200, failAtLimit: true)
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(token: 51, source: source, contentType: "audio/wav", timeBase: 0)
        await engine.load(item, at: 0, playing: true)
        let failed = await log.waitForKind(.failed(.unreachable))
        XCTAssertNotNil(failed)
        let calls = await output.setRateCalls
        XCTAssertEqual(calls.last?.rate, 0)
        await engine.stop()
    }

    /// A flush near the end of an incomplete linear stream restarts decoding.
    func testLinearFlushNearEndReloads() async throws {
        let data = try Fixtures.data("piped-opus.ogg")
        let source = GatedSource(
            data: data,
            initialLimit: data.count,
            isRandomAccess: false,
            reportsComplete: false
        )
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(token: 52, source: source, contentType: "audio/ogg", timeBase: 0)
        await engine.load(item, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        await waitUntil(timeout: 5) { await output.totalQueuedSeconds >= 2.95 }
        let queued = await output.totalQueuedSeconds
        let target = max(0.1, queued - 0.09)
        clock.advance(by: .seconds(target))
        await output.emit(.wasFlushedAutomatically(at: CMTime(seconds: target, preferredTimescale: 600)))
        await waitUntil { await output.flushCount == 2 }
        let flushes = await output.flushCount
        XCTAssertEqual(flushes, 2)
        await waitUntil { await output.enqueued.contains { $0.afterFlush == 2 } }
        let buffers = await output.enqueued
        XCTAssertTrue(buffers.contains { $0.afterFlush == 2 }, "no buffers enqueued after flush")
        await engine.stop()
    }

    /// One failed enqueue rebuilds the output and playback continues.
    func testOutputFailureRebuildsAndContinues() async throws {
        let wav = try Fixtures.data("tone.wav")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        await output.setFailNextEnqueue()
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(
            token: 53,
            source: DataByteSource(data: wav, isRandomAccess: true),
            contentType: "audio/wav",
            timeBase: 0
        )
        await engine.load(item, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        let rebuilds = await output.rebuildCount
        XCTAssertEqual(rebuilds, 1)
        await engine.stop()
    }

    /// Two output failures in a row fail the item.
    func testRepeatedOutputFailureFails() async throws {
        let wav = try Fixtures.data("tone.wav")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        await output.setFailNextEnqueue()
        await output.setFailNextEnqueue()
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(
            token: 54,
            source: DataByteSource(data: wav, isRandomAccess: true),
            contentType: "audio/wav",
            timeBase: 0
        )
        await engine.load(item, at: 0, playing: true)
        let failed = await log.waitForKind(
            .failed(.invalid(detail: "The audio output failed.")),
            timeout: 10
        )
        XCTAssertNotNil(failed)
        await engine.stop()
    }

    /// Pausing just before the end keeps the item from ending until playback resumes.
    func testPauseNearEndDoesNotEndItem() async throws {
        let wav = try Fixtures.data("tone.wav")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(
            token: 55,
            source: DataByteSource(data: wav, isRandomAccess: true),
            contentType: "audio/wav",
            timeBase: 0
        )
        await engine.load(item, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        await engine.pause()
        let seekOK = await engine.seek(to: 2.99, token: 55)
        XCTAssertTrue(seekOK)
        await waitUntil { await output.flushCount == 2 }
        try? await Task.sleep(for: .milliseconds(100))
        clock.advance(by: .seconds(1))
        let endedBefore = await log.waitForKind(.ended, timeout: 0.3)
        XCTAssertNil(endedBefore)
        await engine.play()
        clock.advance(by: .seconds(0.3))
        let ended = await log.waitForKind(.ended)
        XCTAssertNotNil(ended)
        await engine.stop()
    }

    /// A stall freezes the clock at the queued extent instead of past it.
    func testStallFreezesAtQueuedExtent() async throws {
        let wav = try Fixtures.data("tone.wav")
        let source = GatedSource(data: wav, initialLimit: 78 + 88200)
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(token: 56, source: source, contentType: "audio/wav", timeBase: 0)
        await engine.load(item, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        await waitUntil { await output.totalQueuedSeconds >= 0.6 }
        try? await Task.sleep(for: .milliseconds(100))
        let queued = await output.totalQueuedSeconds
        clock.advance(by: .seconds(queued + 0.2))
        let buffering = await log.waitForKind(.buffering, occurrence: 2)
        XCTAssertNotNil(buffering)
        let calls = await output.setRateCalls
        XCTAssertEqual(calls.last?.rate, 0)
        XCTAssertLessThanOrEqual(calls.last?.time ?? .infinity, queued + 0.0001)
        await engine.stop()
    }

    /// Playing before enough audio is queued reports buffering, not playing.
    func testPlayBeforeEnoughAudioShowsBuffering() async throws {
        let data = try Fixtures.data("piped-opus.ogg")
        let source = GatedSource(data: data, initialLimit: 5500, isRandomAccess: false)
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(token: 57, source: source, contentType: "audio/ogg", timeBase: 0)
        await engine.load(item, at: 0, playing: false)
        await waitUntil(timeout: 5) { await output.totalQueuedSeconds > 0 }
        await engine.play()
        let buffering = await log.waitForKind(.buffering)
        XCTAssertNotNil(buffering)
        let playing = await log.waitForKind(.playing, timeout: 0.3)
        XCTAssertNil(playing)
        await engine.stop()
    }

    // MARK: - Gapless playback

    /// Advances the manual clock in 0.25 s steps until the condition holds, or fails after a real-time timeout.
    ///
    /// Each step gives the engine up to 50 ms of real time to react before the clock moves on.
    private func advanceClock(
        _ clock: ManualClock,
        until condition: @escaping @Sendable () async -> Bool,
        timeout: TimeInterval = 20
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while ContinuousClock.now < deadline {
            for _ in 0..<10 {
                if await condition() { return true }
                try? await Task.sleep(for: .milliseconds(5))
            }
            clock.advance(by: .seconds(0.25))
        }
        return await condition()
    }

    /// Plays two songs back to back and checks the second starts exactly at the end of the first.
    ///
    /// - Parameters:
    ///   - name: The format name for failure messages.
    ///   - first: The first song's encoded bytes.
    ///   - second: The second song's encoded bytes.
    ///   - randomAccess: Whether both sources support random access.
    ///   - firstFrames: The first song's expected frame count.
    ///   - firstRate: The first song's sample rate.
    ///   - secondFrames: The second song's expected frame count.
    ///   - secondRate: The second song's sample rate.
    ///   - contentType: The MIME type of both songs.
    private func assertGapless(
        _ name: String,
        first: Data,
        second: Data,
        randomAccess: Bool,
        firstFrames: Int,
        firstRate: Double,
        secondFrames: Int,
        secondRate: Double,
        contentType: String = "audio/flac"
    ) async throws {
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let firstItem = EngineItem(
            token: 1,
            source: DataByteSource(data: first, isRandomAccess: randomAccess),
            contentType: contentType,
            timeBase: 0
        )
        let secondItem = EngineItem(
            token: 2,
            source: DataByteSource(data: second, isRandomAccess: randomAccess),
            contentType: contentType,
            timeBase: 0
        )
        await engine.load(firstItem, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing, "\(name): the first song never started")
        await engine.setNext(secondItem)

        await waitUntil(timeout: 10) {
            await output.enqueued.reduce(0) { $0 + $1.frames } >= firstFrames + secondFrames
        }
        let buffers = await output.enqueued
        let boundary = Double(firstFrames) / firstRate
        let firstSong = buffers.filter { $0.pts < boundary - 1e-6 }
        let secondSong = buffers.filter { $0.pts >= boundary - 1e-6 }
        XCTAssertEqual(firstSong.reduce(0) { $0 + $1.frames }, firstFrames, "\(name): first song frames")
        XCTAssertEqual(secondSong.first?.pts ?? -1, boundary, accuracy: 1e-9, "\(name): second song start")
        XCTAssertEqual(secondSong.reduce(0) { $0 + $1.frames }, secondFrames, "\(name): second song frames")
        if let firstBuffer = secondSong.first {
            XCTAssertEqual(firstBuffer.duration * secondRate, Double(firstBuffer.frames), accuracy: 1, "\(name): second song sample rate")
        }

        let advanced = await advanceClock(clock, until: { await log.count { $0.kind == .advanced } >= 1 })
        XCTAssertTrue(advanced, "\(name): the engine never advanced")
        let events = await log.all()
        let advancedIndex = events.firstIndex { $0.kind == .advanced }
        let firstSecondPosition = events.firstIndex { event in
            guard event.token == 2 else { return false }
            if case .position = event.kind { return true }
            return false
        }
        if let advancedIndex, let firstSecondPosition {
            XCTAssertLessThan(
                advancedIndex,
                firstSecondPosition,
                "\(name): the advance must come before the new song's first position"
            )
        } else {
            XCTFail("\(name): missing advance or position events")
        }
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "\(name): the timeline never ended")
        await engine.stop()
    }

    /// Checks two songs of each format meet at exactly the first song's length.
    func testGaplessPairsMeetExactly() async throws {
        let flac = try Fixtures.data("tone.flac")
        try await assertGapless(
            "flac then flac",
            first: flac,
            second: flac,
            randomAccess: true,
            firstFrames: 132_300,
            firstRate: 44_100,
            secondFrames: 132_300,
            secondRate: 44_100
        )
        let mp3 = try Fixtures.data("tone-128k.mp3")
        try await assertGapless(
            "mp3 then mp3",
            first: mp3,
            second: mp3,
            randomAccess: true,
            firstFrames: 132_300,
            firstRate: 44_100,
            secondFrames: 132_300,
            secondRate: 44_100,
            contentType: "audio/mpeg"
        )
        let aac = try Fixtures.data("tone-aac.m4a")
        try await assertGapless(
            "aac then aac",
            first: aac,
            second: aac,
            randomAccess: true,
            firstFrames: 132_300,
            firstRate: 44_100,
            secondFrames: 132_300,
            secondRate: 44_100,
            contentType: "audio/mp4"
        )
        let opus = try Fixtures.data("piped-opus.ogg")
        try await assertGapless(
            "opus then opus",
            first: opus,
            second: opus,
            randomAccess: false,
            firstFrames: 144_000,
            firstRate: 48_000,
            secondFrames: 144_000,
            secondRate: 48_000,
            contentType: "audio/ogg"
        )
    }

    /// Checks a 48 kHz Opus song follows a 44.1 kHz FLAC song at the exact timeline boundary.
    func testGaplessAcrossSampleRates() async throws {
        let flac = try Fixtures.data("tone.flac")
        let opus = try Fixtures.data("tone-opus.ogg")
        try await assertGapless(
            "flac then opus",
            first: flac,
            second: opus,
            randomAccess: true,
            firstFrames: 132_300,
            firstRate: 44_100,
            secondFrames: 144_000,
            secondRate: 48_000
        )
    }

    /// Removing the next song while its chunks are being queued drops them and ends the heard song on time.
    func testRemovingNextWhileItsChunksQueueDropsThem() async throws {
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock, capacity: 0.5)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let first = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        let second = EngineItem(
            token: 2,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(first, at: 0, playing: true)
        let started = await advanceClock(clock, until: { await log.count(where: { $0.kind == .playing }) >= 1 })
        XCTAssertTrue(started, "the first song never started")
        await engine.setNext(second)

        let queued = await advanceClock(clock, until: {
            await output.enqueued.contains { $0.pts >= 3.0 }
        })
        XCTAssertTrue(queued, "the second song's chunks were never queued")
        await engine.setNext(nil)
        try? await Task.sleep(for: .milliseconds(50))

        let remaining = await output.enqueued
        XCTAssertTrue(remaining.allSatisfy { $0.pts < 3.0 }, "the second song's buffers were not flushed")
        let flushes = await output.flushCount
        XCTAssertEqual(flushes, 1, "the heard song was reloaded")
        let partialFlushes = await output.flushFromCount
        XCTAssertEqual(partialFlushes, 1)
        let bufferings = await log.count { $0.kind == .buffering }
        XCTAssertEqual(bufferings, 1, "the heard song started over")
        let advanced = await log.count { $0.kind == .advanced }
        XCTAssertEqual(advanced, 0, "the engine advanced into the removed song")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the heard song never ended")
        await engine.stop()
    }

    /// A slow next source ends the heard song on time instead of waiting for the next song.
    func testSlowNextSourceDoesNotDelayTheEnd() async throws {
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let first = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        let gated = GatedSource(data: flac, initialLimit: 0)
        let second = EngineItem(token: 2, source: gated, contentType: "audio/flac", timeBase: 0)
        await engine.load(first, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        await engine.setNext(second)
        try? await Task.sleep(for: .milliseconds(50))

        var steps = 0
        while steps <= 16, await log.count(where: { $0.kind == .ended }) == 0 {
            clock.advance(by: .seconds(0.25))
            steps += 1
            try? await Task.sleep(for: .milliseconds(20))
        }
        let ended = await log.count { $0.kind == .ended }
        XCTAssertEqual(ended, 1, "the heard song never ended")
        XCTAssertEqual(clock.currentSeconds, 3.0, accuracy: 0.3, "the end was late")
        let bufferings = await log.count { $0.kind == .buffering }
        XCTAssertEqual(bufferings, 1, "the engine reported buffering before the end")
        let advanced = await log.count { $0.kind == .advanced }
        XCTAssertEqual(advanced, 0)
        await engine.stop()
    }

    /// A configuration-change flush suggested for the next song reloads once when that song is heard.
    func testConfigurationFlushOnNextSongReloadsOnce() async throws {
        let flac = try Fixtures.data("tone.flac")
        let opus = try Fixtures.data("tone-opus.ogg")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let first = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        let second = EngineItem(
            token: 2,
            source: DataByteSource(data: opus, isRandomAccess: true),
            contentType: "audio/ogg",
            timeBase: 0
        )
        await engine.load(first, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        await waitUntil(timeout: 10) {
            await output.enqueued.reduce(0) { $0 + $1.frames } >= 132_300
        }
        await output.setSuggestConfigChangeNext()
        await engine.setNext(second)
        await waitUntil(timeout: 10) {
            await output.enqueued.contains { $0.pts >= 3.0 }
        }
        let flushesBefore = await output.flushCount
        XCTAssertEqual(flushesBefore, 1, "a suggested flush reloaded a song that is not heard yet")

        let advanced = await advanceClock(clock, until: { await log.count { $0.kind == .advanced } >= 1 })
        XCTAssertTrue(advanced)
        await waitUntil(timeout: 10) { await output.flushCount == 2 }
        for _ in 0..<8 {
            clock.advance(by: .seconds(0.25))
            try? await Task.sleep(for: .milliseconds(10))
        }
        let flushes = await output.flushCount
        XCTAssertEqual(flushes, 2, "the engine reloaded more than once")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the second song never ended")
        await engine.stop()
    }

    /// A seek with the first song's token after the boundary is refused.
    func testSeekWithOldTokenAfterBoundaryIsRefused() async throws {
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let first = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        let second = EngineItem(
            token: 2,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(first, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        await engine.setNext(second)
        await waitUntil(timeout: 10) {
            await output.enqueued.reduce(0) { $0 + $1.frames } >= 264_600
        }
        let advanced = await advanceClock(clock, until: { await log.count { $0.kind == .advanced } >= 1 })
        XCTAssertTrue(advanced)

        let refused = await engine.seek(to: 1.0, token: 1)
        XCTAssertFalse(refused, "a seek with the old token reached the new song")
        let accepted = await engine.seek(to: 1.0, token: 2)
        XCTAssertTrue(accepted, "a seek with the heard token was refused")
        await engine.stop()
    }

    /// A refused partial flush restarts the heard song at its current position.
    func testRefusedPartialFlushRestartsTheHeardSong() async throws {
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock, capacity: 0.5)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let first = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        let second = EngineItem(
            token: 2,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(first, at: 0, playing: true)
        let started = await advanceClock(clock, until: { await log.count(where: { $0.kind == .playing }) >= 1 })
        XCTAssertTrue(started, "the first song never started")
        await engine.setNext(second)
        let queued = await advanceClock(clock, until: {
            await output.enqueued.contains { $0.pts >= 3.0 }
        })
        XCTAssertTrue(queued)
        await output.setFlushFromAnswer(false)
        await engine.setNext(nil)
        try? await Task.sleep(for: .milliseconds(50))

        let flushes = await output.flushCount
        XCTAssertEqual(flushes, 2, "the heard song was not reloaded after a refused flush")
        let bufferings = await log.count { $0.kind == .buffering }
        XCTAssertEqual(bufferings, 2, "the heard song did not restart at its position")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the restarted song never ended")
        let advanced = await log.count { $0.kind == .advanced }
        XCTAssertEqual(advanced, 0)
        await engine.stop()
    }

    /// Seeking back while the next song is queued plays both songs in full afterwards.
    func testSeekBackWithNextQueuedPlaysBothInFull() async throws {
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let first = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        let second = EngineItem(
            token: 2,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(first, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        await engine.setNext(second)
        await waitUntil(timeout: 10) {
            await output.enqueued.reduce(0) { $0 + $1.frames } >= 264_600
        }
        for _ in 0..<4 {
            clock.advance(by: .seconds(0.25))
            try? await Task.sleep(for: .milliseconds(20))
        }
        let seeked = await engine.seek(to: 0.5, token: 1)
        XCTAssertTrue(seeked)
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the songs never ended after seeking back")
        let advanced = await log.count { $0.kind == .advanced }
        XCTAssertEqual(advanced, 1, "the queued next song was not played after the seek")
        let afterSeek = await output.enqueued.filter { $0.afterFlush == 2 }
        let expected = (132_300 - 22_050) + 132_300
        XCTAssertEqual(afterSeek.reduce(0) { $0 + $1.frames }, expected, "the songs did not play in full after the seek")
        await engine.stop()
    }

    /// A next song set after the first finished playing still follows without a gap.
    func testNextAfterTheFirstSongIsQueuedPlaysThrough() async throws {
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let first = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(first, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        await waitUntil(timeout: 10) {
            await output.enqueued.reduce(0) { $0 + $1.frames } >= 132_300
        }
        try? await Task.sleep(for: .milliseconds(80))
        let second = EngineItem(
            token: 2,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.setNext(second)
        await waitUntil(timeout: 10) {
            await output.enqueued.reduce(0) { $0 + $1.frames } >= 264_600
        }
        let advanced = await advanceClock(clock, until: { await log.count { $0.kind == .advanced } >= 1 })
        XCTAssertTrue(advanced, "the late next song never became heard")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended)
        await engine.stop()
    }

    /// A next song that fails before its first chunk is dropped and reported, and the heard song plays on.
    func testNextFailingBeforeItsFirstChunkIsReported() async throws {
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let first = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(first, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        let broken = EngineItem(token: 2, source: FailingSource(error: .decoding), contentType: "audio/flac", timeBase: 0)
        await engine.setNext(broken)
        let failed = await log.waitFor { event in
            event.token == 2 && { if case .failed = event.kind { return true } else { return false } }()
        }
        XCTAssertNotNil(failed, "the broken next song was not reported")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the heard song did not end after the next song failed")
        let advanced = await log.count { $0.kind == .advanced }
        XCTAssertEqual(advanced, 0)
        await engine.stop()
    }

    /// A next song that fails after queuing some chunks reports its failure once it is heard.
    func testNextFailingAfterItsFirstChunkReportsWhenHeard() async throws {
        let flac = try Fixtures.data("tone.flac")
        let wav = try Fixtures.data("tone.wav")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let first = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(first, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        await waitUntil(timeout: 10) {
            await output.enqueued.reduce(0) { $0 + $1.frames } >= 132_300
        }
        let partial = GatedSource(data: wav, initialLimit: 78 + 88_200, failAtLimit: true)
        let second = EngineItem(token: 2, source: partial, contentType: "audio/wav", timeBase: 0)
        await engine.setNext(second)
        await waitUntil(timeout: 10) {
            await output.enqueued.contains { $0.pts >= 3.0 }
        }
        try? await Task.sleep(for: .milliseconds(80))
        let earlyFailure = await log.count { event in
            event.token == 2 && { if case .failed = event.kind { return true } else { return false } }()
        }
        XCTAssertEqual(earlyFailure, 0, "the failure of a song not heard yet was reported early")
        let advanced = await advanceClock(clock, until: { await log.count { $0.kind == .advanced } >= 1 })
        XCTAssertTrue(advanced)
        let reported = await log.waitFor { event in
            event.token == 2 && { if case .failed = event.kind { return true } else { return false } }()
        }
        XCTAssertNotNil(reported, "the kept failure was not reported once the song was heard")
        let events = await log.all()
        let advancedIndex = events.firstIndex { $0.kind == .advanced }
        let failedIndex = events.firstIndex { event in
            event.token == 2 && { if case .failed = event.kind { return true } else { return false } }()
        }
        if let advancedIndex, let failedIndex {
            XCTAssertLessThan(advancedIndex, failedIndex, "the failure must come after the advance")
        }
        await engine.stop()
    }

    /// A pause that arrives while a restart flushes still leaves the restarted song paused.
    func testPauseDuringRestartIsKept() async throws {
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(item, at: 0, playing: true)
        let started = await advanceClock(clock, until: { await log.count(where: { $0.kind == .playing }) >= 1 })
        XCTAssertTrue(started, "the song never started")

        await output.holdNextFlush()
        let seekTask = Task { await engine.seek(to: 1.0, token: 1) }
        await waitUntil(timeout: 5) { await output.isHoldingFlush }
        await engine.pause()
        await output.releaseFlush()
        let seeked = await seekTask.value
        XCTAssertTrue(seeked)

        try? await Task.sleep(for: .milliseconds(80))
        let playing = await log.count(where: { $0.kind == .playing })
        XCTAssertEqual(playing, 1, "the paused song started playing again")
        let rates = await output.setRateCalls.map(\.rate)
        XCTAssertEqual(rates.last, 0, "the paused song kept the clock running")
        clock.advance(by: .seconds(1))
        try? await Task.sleep(for: .milliseconds(60))
        let playingAfterClock = await log.count(where: { $0.kind == .playing })
        XCTAssertEqual(playingAfterClock, 1)
        await engine.stop()
    }

    /// An automatic flush suggested for a queued next song reloads the heard song.
    func testAutoFlushOnNextSongReloads() async throws {
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let first = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        let second = EngineItem(
            token: 2,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(first, at: 0, playing: true)
        let playing = await log.waitForKind(.playing, occurrence: 1)
        XCTAssertNotNil(playing)
        await waitUntil(timeout: 10) {
            await output.enqueued.reduce(0) { $0 + $1.frames } >= 132_300
        }
        await output.setSuggestFlushNext()
        await engine.setNext(second)
        await waitUntil(timeout: 10) { await output.flushCount == 2 }
        let flushes = await output.flushCount
        XCTAssertEqual(flushes, 2, "the heard song was not reloaded for the automatic flush")
        let ended = await advanceClock(clock, until: { await log.count(where: { $0.kind == .ended }) >= 1 })
        XCTAssertTrue(ended, "the songs never ended after the reload")
        await engine.stop()
    }

    // MARK: - Replacing the heard file

    /// The buffers of one output timeline must meet at every boundary, with no hole and no overlap.
    ///
    /// - Parameters:
    ///   - buffers: The recorded buffers, in enqueue order.
    ///   - message: What the failure says.
    private func assertContiguous(_ buffers: [EnqueuedBuffer], _ message: String) {
        var cursor: TimeInterval = 0
        for buffer in buffers {
            XCTAssertEqual(buffer.pts, cursor, accuracy: 1e-4, "\(message): hole or overlap at \(buffer.pts)")
            cursor = buffer.pts + buffer.duration
        }
    }

    /// The number of a buffer's frames per second, which tells the file it came from.
    private func rate(_ buffer: EnqueuedBuffer) -> Double {
        buffer.duration > 0 ? Double(buffer.frames) / buffer.duration : 0
    }

    /// Loads an Opus quick copy as a growing stream with limited queuing, then plays it.
    private func startQuickCopy(
        _ opus: Data,
        clock: ManualClock,
        output: FakePCMOutput,
        engine: SampleBufferEngine,
        log: EventLog
    ) async -> EngineItem {
        let item = EngineItem(
            token: 1,
            source: DataByteSource(data: opus, isRandomAccess: false),
            contentType: "audio/ogg",
            timeBase: 0
        )
        await engine.load(item, at: 0, playing: true)
        let playing = await advanceClock(clock, until: { await log.count { $0.kind == .playing } >= 1 })
        XCTAssertTrue(playing, "the quick copy never started")
        return item
    }

    /// The better file of the same song.
    private func betterItem(_ flac: Data, token: Int) -> EngineItem {
        EngineItem(
            token: token,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
    }

    /// Checks a quick copy at 48 kHz switches to the 44.1 kHz FLAC without a gap and reports `.replaced` once.
    func testReplacementTakesOverWithoutAGapAcrossSampleRates() async throws {
        let opus = try Fixtures.data("piped-opus.ogg")
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock, capacity: 0.5)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = await startQuickCopy(opus, clock: clock, output: output, engine: engine, log: log)
        await advanceClock(clock, until: { await output.enqueued.contains { $0.pts > 0.2 } })
        await engine.replaceCurrent(with: betterItem(flac, token: item.token), shift: 0)

        let replaced = await advanceClock(clock, until: { await log.count { $0.kind == .replaced } >= 1 })
        XCTAssertTrue(replaced, "the better file never took over")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the song never ended")

        let buffers = await output.enqueued
        assertContiguous(buffers, "across the switch")
        let betterBuffers = buffers.filter { abs(rate($0) - 44_100) < 1 }
        let quickBuffers = buffers.filter { abs(rate($0) - 48_000) < 1 }
        XCTAssertFalse(betterBuffers.isEmpty, "no buffer came from the better file")
        XCTAssertFalse(quickBuffers.isEmpty, "the quick copy was never heard")
        XCTAssertLessThan(quickBuffers.last?.pts ?? 0, betterBuffers.first?.pts ?? 0)
        // With no shift the better file ends the song where the quick copy would have.
        XCTAssertEqual(buffers.last.map { $0.pts + $0.duration } ?? 0, 3.0, accuracy: 0.02)
        let replacedCount = await log.count { $0.kind == .replaced }
        let advancedCount = await log.count { $0.kind == .advanced }
        let failedCount = await log.count {
            if case .failed = $0.kind { return true }
            return false
        }
        let bufferingCount = await log.count { $0.kind == .buffering }
        let flushes = await output.flushCount
        XCTAssertEqual(replacedCount, 1)
        XCTAssertEqual(advancedCount, 0)
        XCTAssertEqual(failedCount, 0)
        XCTAssertEqual(bufferingCount, 1, "the switch reported buffering")
        XCTAssertEqual(flushes, 1, "the switch flushed the output")
        await engine.stop()
    }

    /// A shift moves the reported position by the alignment, and the better file ends the song at its own length.
    func testReplacementShiftMovesThePosition() async throws {
        let opus = try Fixtures.data("piped-opus.ogg")
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock, capacity: 0.5)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = await startQuickCopy(opus, clock: clock, output: output, engine: engine, log: log)
        await advanceClock(clock, until: { await output.enqueued.contains { $0.pts > 0.2 } })
        await engine.replaceCurrent(with: betterItem(flac, token: item.token), shift: 0.25)

        let replaced = await advanceClock(clock, until: { await log.count { $0.kind == .replaced } >= 1 })
        XCTAssertTrue(replaced, "the better file never took over")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the song never ended")

        let buffers = await output.enqueued
        assertContiguous(buffers, "across the shifted switch")
        let boundary = buffers.first { abs(rate($0) - 44_100) < 1 }?.pts ?? 0
        XCTAssertGreaterThan(boundary, 0.2)
        // The better file starts 0.25 s into itself where the quick copy was at the boundary, and ends at its 3 s.
        XCTAssertEqual(buffers.last.map { $0.pts + $0.duration } ?? 0, 3.0 - 0.25, accuracy: 0.02)

        let events = await log.all()
        let replacedIndex = events.firstIndex { $0.kind == .replaced }
        let firstPosition = events[(replacedIndex ?? 0)...].first { event in
            if case .position = event.kind { return true }
            return false
        }
        let position = firstPosition.flatMap { event -> TimeInterval? in
            if case .position(let value, _) = event.kind { return value }
            return nil
        }
        let shifted = (position ?? -1) - (boundary + 0.25)
        XCTAssertGreaterThanOrEqual(shifted, -0.02, "the reported position ignored the shift")
        XCTAssertLessThanOrEqual(shifted, 0.4, "the reported position moved past the boundary and the shift")
        await engine.stop()
    }

    /// A better file that delivers nothing never holds up the quick copy, which ends on time.
    func testSlowReplacementKeepsTheQuickCopyPlayingToItsEnd() async throws {
        let opus = try Fixtures.data("piped-opus.ogg")
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock, capacity: 0.5)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = await startQuickCopy(opus, clock: clock, output: output, engine: engine, log: log)
        let gated = GatedSource(data: flac, initialLimit: 0, isRandomAccess: true)
        await engine.replaceCurrent(
            with: EngineItem(token: item.token, source: gated, contentType: "audio/flac", timeBase: 0),
            shift: 0
        )
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the quick copy never ended")
        let queuedDuration = await output.enqueued.reduce(0.0) { $0 + $1.duration }
        XCTAssertEqual(queuedDuration, 3.0, accuracy: 0.02, "the quick copy did not end at its own length")
        let replaced = await log.count { $0.kind == .replaced }
        let bufferings = await log.count { $0.kind == .buffering }
        XCTAssertEqual(replaced, 0)
        XCTAssertEqual(bufferings, 1, "the engine reported buffering")
        assertContiguous(await output.enqueued, "with a silent better file")
        await engine.stop()
    }

    /// A better file that cannot be decoded is dropped and the quick copy plays to its end.
    func testFailingReplacementKeepsTheQuickCopyPlaying() async throws {
        let opus = try Fixtures.data("piped-opus.ogg")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock, capacity: 0.5)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = await startQuickCopy(opus, clock: clock, output: output, engine: engine, log: log)
        let broken = EngineItem(
            token: item.token,
            source: DataByteSource(data: Data([0x01, 0x02, 0x03, 0x04]), isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.replaceCurrent(with: broken, shift: 0)
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the quick copy never ended")
        let replaced = await log.count { $0.kind == .replaced }
        XCTAssertEqual(replaced, 0)
        let events = await log.all()
        let failures = events.filter { event in
            if case .failed = event.kind { return true }
            return false
        }
        XCTAssertTrue(failures.isEmpty, "the failed better file was reported: \(failures)")
        assertContiguous(await output.enqueued, "with a failed better file")
        await engine.stop()
    }

    /// A better file that arrives while paused takes over once playback resumes.
    func testReplacementWhilePausedTakesOverOnPlay() async throws {
        let opus = try Fixtures.data("piped-opus.ogg")
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock, capacity: 0.5)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = await startQuickCopy(opus, clock: clock, output: output, engine: engine, log: log)
        await advanceClock(clock, until: { await output.enqueued.contains { $0.pts > 0.2 } })
        await engine.pause()
        let paused = await log.waitForKind(.paused)
        XCTAssertNotNil(paused)
        let pausedAt = clock.currentSeconds
        await engine.replaceCurrent(with: betterItem(flac, token: item.token), shift: 0)
        for _ in 0..<6 {
            clock.advance(by: .seconds(0.25))
            try? await Task.sleep(for: .milliseconds(20))
        }
        let replacedWhilePaused = await log.count { $0.kind == .replaced }
        XCTAssertEqual(replacedWhilePaused, 0, "the switch happened while paused")
        XCTAssertEqual(clock.currentSeconds, pausedAt + 1.5, accuracy: 0.01)

        await engine.play()
        let replaced = await advanceClock(clock, until: { await log.count { $0.kind == .replaced } >= 1 })
        XCTAssertTrue(replaced, "the better file never took over after the pause")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the song never ended")
        let buffers = await output.enqueued
        assertContiguous(buffers, "across the switch after a pause")
        XCTAssertEqual(buffers.last.map { $0.pts + $0.duration } ?? 0, 3.0, accuracy: 0.02)
        let bufferings = await log.count { $0.kind == .buffering }
        XCTAssertEqual(bufferings, 1)
        await engine.stop()
    }

    /// A seek before the better file was queued restarts with the better file at the shifted position.
    func testSeekBeforeTheSwitchRestartsWithTheBetterFile() async throws {
        let opus = try Fixtures.data("piped-opus.ogg")
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock, capacity: 0.5)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = await startQuickCopy(opus, clock: clock, output: output, engine: engine, log: log)
        await advanceClock(clock, until: { await output.enqueued.contains { $0.pts > 0.2 } })
        await engine.replaceCurrent(with: betterItem(flac, token: item.token), shift: 0)
        // Let the better file decode some audio, so the seek moves over to it.
        try? await Task.sleep(for: .milliseconds(250))
        let ok = await engine.seek(to: 1.2, token: item.token)
        XCTAssertTrue(ok, "the seek was refused")

        let replaced = await advanceClock(clock, until: { await log.count { $0.kind == .replaced } >= 1 })
        XCTAssertTrue(replaced, "the restart did not report the better file")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the song never ended after the seek")
        let replacedCount = await log.count { $0.kind == .replaced }
        let flushes = await output.flushCount
        XCTAssertEqual(replacedCount, 1)
        XCTAssertEqual(flushes, 2, "the seek did not restart the output")
        let buffers = await output.enqueued
        let restarted = buffers.filter { $0.afterFlush >= 2 }
        XCTAssertFalse(restarted.isEmpty)
        for buffer in restarted {
            XCTAssertLessThan(abs(rate(buffer) - 44_100), 1, "a buffer after the seek came from the quick copy")
        }
        XCTAssertEqual(restarted.first?.pts ?? -1, 0, accuracy: 1e-6)
        let positions = await log.all().compactMap { event -> TimeInterval? in
            if case .position(let value, _) = event.kind, event.token == 1 { return value }
            return nil
        }
        XCTAssertTrue(positions.contains { $0 >= 1.2 && $0 < 1.7 }, "no position near the seek target: \(positions.suffix(5))")
        await engine.stop()
    }

    /// A seek after the better file was queued but before it is heard throws the queued audio away and plays it from the target.
    func testSeekAfterTheSwitchIsQueuedPlaysTheBetterFileFromTheTarget() async throws {
        let opus = try Fixtures.data("piped-opus.ogg")
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock, capacity: 1.0)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = await startQuickCopy(opus, clock: clock, output: output, engine: engine, log: log)
        await advanceClock(clock, until: { await output.enqueued.contains { $0.pts > 0.5 } })
        await engine.replaceCurrent(with: betterItem(flac, token: item.token), shift: 0)
        var queued = false
        var steps = 0
        while steps < 40, !queued {
            clock.advance(by: .seconds(0.25))
            steps += 1
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(5))
                if await output.enqueued.contains(where: { abs(rate($0) - 44_100) < 1 }) {
                    queued = true
                    break
                }
            }
        }
        XCTAssertTrue(queued, "the better file was never queued")
        let replacedBefore = await log.count { $0.kind == .replaced }
        XCTAssertEqual(replacedBefore, 0, "the better file was already heard")

        let ok = await engine.seek(to: 0.5, token: item.token)
        XCTAssertTrue(ok, "the seek was refused")
        let replaced = await advanceClock(clock, until: { await log.count { $0.kind == .replaced } >= 1 })
        XCTAssertTrue(replaced, "the restart did not report the better file")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the song never ended")
        let buffers = await output.enqueued
        let restarted = buffers.filter { $0.afterFlush >= 2 }
        XCTAssertFalse(restarted.isEmpty)
        for buffer in restarted {
            XCTAssertLessThan(abs(rate(buffer) - 44_100), 1, "a buffer after the seek came from the quick copy")
        }
        assertContiguous(restarted, "after the seek")
        XCTAssertEqual(restarted.last.map { $0.pts + $0.duration } ?? 0, 2.5, accuracy: 0.03)
        await engine.stop()
    }

    /// A better file that arrives once the quick copy is completely queued is dropped.
    func testReplacementAfterTheQuickCopyIsCompletelyQueuedIsDropped() async throws {
        let opus = try Fixtures.data("piped-opus.ogg")
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = await startQuickCopy(opus, clock: clock, output: output, engine: engine, log: log)
        await waitUntil(timeout: 10) {
            await output.enqueued.reduce(0) { $0 + $1.frames } >= 144_000
        }
        try? await Task.sleep(for: .milliseconds(60))
        await engine.replaceCurrent(with: betterItem(flac, token: item.token), shift: 0)
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the quick copy never ended")
        let replaced = await log.count { $0.kind == .replaced }
        XCTAssertEqual(replaced, 0)
        let buffers = await output.enqueued
        XCTAssertTrue(buffers.allSatisfy { abs(rate($0) - 48_000) < 1 }, "a buffer came from the dropped better file")
        XCTAssertEqual(buffers.reduce(0.0) { $0 + $1.duration }, 3.0, accuracy: 0.02)
        await engine.stop()
    }

    /// A seek while a better file is still undecoded restarts the heard file and keeps the better file for later.
    func testSeekWhileTheBetterFileIsUndecodedKeepsItForTheJoin() async throws {
        let flac = try Fixtures.data("tone.flac")
        let opus = try Fixtures.data("tone-opus.ogg")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock, capacity: 1.0)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(item, at: 0, playing: true)
        let playing = await advanceClock(clock, until: { await log.count { $0.kind == .playing } >= 1 })
        XCTAssertTrue(playing)
        let gated = GatedSource(data: opus, initialLimit: 0, isRandomAccess: true)
        await engine.replaceCurrent(
            with: EngineItem(token: 1, source: gated, contentType: "audio/ogg", timeBase: 0),
            shift: 0
        )
        let ok = await engine.seek(to: 0.3, token: 1)
        XCTAssertTrue(ok, "the seek was refused while the better file had no audio")
        let flushes = await output.flushCount
        XCTAssertEqual(flushes, 2, "the seek did not restart the heard file")
        gated.release(limit: opus.count)

        let replaced = await advanceClock(clock, until: { await log.count { $0.kind == .replaced } >= 1 })
        XCTAssertTrue(replaced, "the better file never took over after the seek")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the song never ended")
        let buffers = await output.enqueued
        let restarted = buffers.filter { $0.afterFlush >= 2 }
        assertContiguous(restarted, "across the seek and the later switch")
        XCTAssertTrue(restarted.contains { abs(rate($0) - 48_000) < 1 }, "no buffer came from the better file")
        XCTAssertTrue(restarted.prefix(4).allSatisfy { abs(rate($0) - 44_100) < 1 }, "the restarted file was not the heard one")
        let replacedCount = await log.count { $0.kind == .replaced }
        XCTAssertEqual(replacedCount, 1)
        await engine.stop()
    }

    /// A seek does not switch to a better file that failed.
    func testSeekDoesNotSwitchToAFailedBetterFile() async throws {
        let flac = try Fixtures.data("tone.flac")
        let clock = ManualClock()
        let output = FakePCMOutput(clock: clock, capacity: 1.0)
        let engine = SampleBufferEngine(output: output, clock: clock)
        let (log, collector) = startLog(for: engine)
        defer { collector.cancel() }

        let item = EngineItem(
            token: 1,
            source: DataByteSource(data: flac, isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.load(item, at: 0, playing: true)
        let playing = await advanceClock(clock, until: { await log.count { $0.kind == .playing } >= 1 })
        XCTAssertTrue(playing)
        let broken = EngineItem(
            token: 1,
            source: DataByteSource(data: Data([0x01, 0x02, 0x03, 0x04]), isRandomAccess: true),
            contentType: "audio/flac",
            timeBase: 0
        )
        await engine.replaceCurrent(with: broken, shift: 0)
        try? await Task.sleep(for: .milliseconds(80))
        let ok = await engine.seek(to: 0.3, token: 1)
        XCTAssertTrue(ok, "the seek was refused")
        let ended = await advanceClock(clock, until: { await log.count { $0.kind == .ended } >= 1 })
        XCTAssertTrue(ended, "the song never ended")
        let events = await log.all()
        let replacedCount = events.filter { $0.kind == .replaced }.count
        let failures = events.filter { event in
            if case .failed = event.kind { return true }
            return false
        }
        XCTAssertEqual(replacedCount, 0, "the failed better file was taken over")
        XCTAssertTrue(failures.isEmpty, "the failed better file was reported: \(failures)")
        let restarted = await output.enqueued.filter { $0.afterFlush >= 2 }
        XCTAssertFalse(restarted.isEmpty)
        for buffer in restarted {
            XCTAssertLessThan(abs(rate(buffer) - 44_100), 1, "a buffer after the seek came from the failed file")
        }
        assertContiguous(restarted, "after the seek")
        XCTAssertEqual(restarted.last.map { $0.pts + $0.duration } ?? 0, 2.7, accuracy: 0.03)
        await engine.stop()
    }

    /// Slicing a chunk keeps the frames asked for, and a fade moves the gain from one end to the other.
    func testChunkFramesAndFades() {
        let source = [Float](arrayLiteral: 0, 1, 2, 3, 4, 5, 6, 7)
        let data = source.withUnsafeBufferPointer { Data(buffer: $0) }
        let chunk = PCMChunk(data: data, frameCount: 4, sampleRate: 1000, channels: 2)

        let middle = chunk.frames(1..<3)
        XCTAssertEqual(middle.frameCount, 2)
        XCTAssertEqual(floats(of: middle), [2, 3, 4, 5])

        let fadedOut = floats(of: chunk.faded(from: 0, length: 4, rising: false))
        XCTAssertEqual(fadedOut[0], 0, accuracy: 1e-6)
        XCTAssertEqual(fadedOut[1], 1, accuracy: 1e-6)
        XCTAssertEqual(fadedOut[2], 2 * 0.75, accuracy: 1e-6)
        XCTAssertEqual(fadedOut[4], 4 * 0.5, accuracy: 1e-6)
        XCTAssertEqual(fadedOut[6], 6 * 0.25, accuracy: 1e-6)

        let fadedIn = floats(of: chunk.faded(from: 1, length: 4, rising: true))
        XCTAssertEqual(fadedIn[0], 0 * 0.25, accuracy: 1e-6)
        XCTAssertEqual(fadedIn[2], 2 * 0.5, accuracy: 1e-6)
        XCTAssertEqual(fadedIn[6], 6 * 1, accuracy: 1e-6)

        let done = floats(of: chunk.faded(from: 4, length: 4, rising: true))
        XCTAssertEqual(done, source)
        let doneOut = floats(of: chunk.faded(from: 4, length: 4, rising: false))
        XCTAssertEqual(doneOut, source)
    }

    /// Reads a chunk's interleaved float samples.
    private func floats(of chunk: PCMChunk) -> [Float] {
        chunk.data.withUnsafeBytes { raw in
            (0..<chunk.frameCount * chunk.channels).map { index in
                raw.loadUnaligned(fromByteOffset: index * MemoryLayout<Float>.size, as: Float.self)
            }
        }
    }
}

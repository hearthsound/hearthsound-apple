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

        let seekOK = await engine.seek(to: 2.0)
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
        let beyond = await engine.seek(to: 5.0)
        XCTAssertFalse(beyond)
        let negative = await engine.seek(to: -1.0)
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

        let seekOK = await engine.seek(to: 1.5)
        XCTAssertTrue(seekOK)
        let playing2 = await log.waitForKind(.playing, occurrence: 2)
        XCTAssertNotNil(playing2, "engine never restarted after linear seek")
        let flushes = await output.flushCount
        XCTAssertEqual(flushes, 2)

        clock.advance(by: .seconds(0.25))
        let position = await log.waitForPosition(atLeast: 1.6)
        XCTAssertNotNil(position)
        let latest = await log.latestPosition()?.value ?? -1
        XCTAssertEqual(latest, 1.75, accuracy: 0.1)

        clock.advance(by: .seconds(1.3))
        let ended = await log.waitForKind(.ended)
        XCTAssertNotNil(ended, "engine never ended after linear seek")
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
        let failed = await log.waitForKind(.failed(.unreachable), timeout: 10)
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
        await waitUntil { await output.totalQueuedSeconds >= 2.95 }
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
        let playing = await log.waitForKind(.playing, occurrence: 1, timeout: 10)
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
        let seekOK = await engine.seek(to: 2.99)
        XCTAssertTrue(seekOK)
        await waitUntil { await output.flushCount == 2 }
        try? await Task.sleep(for: .milliseconds(100))
        clock.advance(by: .seconds(1))
        let endedBefore = await log.waitForKind(.ended, timeout: 0.3)
        XCTAssertNil(endedBefore)
        await engine.play()
        clock.advance(by: .seconds(0.3))
        let ended = await log.waitForKind(.ended, timeout: 3)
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
        await waitUntil { await output.totalQueuedSeconds > 0 }
        await engine.play()
        let buffering = await log.waitForKind(.buffering)
        XCTAssertNotNil(buffering)
        let playing = await log.waitForKind(.playing, timeout: 0.3)
        XCTAssertNil(playing)
        await engine.stop()
    }
}

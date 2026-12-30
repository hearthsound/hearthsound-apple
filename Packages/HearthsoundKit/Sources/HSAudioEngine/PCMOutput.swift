// SPDX-License-Identifier: MPL-2.0
// PCMOutput: the sample-buffer sink and its CoreMedia implementation.
import AVFoundation
import CoreMedia
import Foundation
import HSModel

/// The PCM sample layout expected from every decoder.
struct PCMFormat: Sendable, Equatable {
    /// The sample rate in hertz.
    let sampleRate: Double
    /// The number of interleaved channels.
    let channels: Int

    /// The number of bytes in one interleaved frame.
    var bytesPerFrame: Int {
        channels * MemoryLayout<Float>.size
    }

    /// The Core Audio stream description for interleaved 32-bit float samples.
    var streamDescription: AudioStreamBasicDescription {
        let bytes = UInt32(bytesPerFrame)
        return AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: AudioFormatFlags(kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked),
            mBytesPerPacket: bytes,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytes,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }
}

/// One decoded chunk of interleaved 32-bit float PCM.
struct PCMChunk: Sendable {
    /// The interleaved float samples.
    let data: Data
    /// The number of sample frames in `data`.
    let frameCount: Int
    /// The sample rate in hertz.
    let sampleRate: Double
    /// The number of channels.
    let channels: Int

    /// The chunk's frames in a range.
    ///
    /// - Parameter range: The frames to keep, inside the chunk.
    /// - Returns: A chunk with only those frames.
    func frames(_ range: Range<Int>) -> PCMChunk {
        let frameSize = channels * MemoryLayout<Float>.size
        let first = data.startIndex + range.lowerBound * frameSize
        let last = data.startIndex + range.upperBound * frameSize
        return PCMChunk(
            data: Data(data[first..<last]),
            frameCount: range.count,
            sampleRate: sampleRate,
            channels: channels
        )
    }

    /// The chunk with a linear fade over its frames.
    ///
    /// - Parameters:
    ///   - offset: How many frames of the fade lie before this chunk.
    ///   - length: The length of the whole fade in frames; frames after it keep their level.
    ///   - rising: Whether the sound fades in; otherwise it fades out.
    /// - Returns: The faded chunk.
    func faded(from offset: Int, length: Int, rising: Bool) -> PCMChunk {
        var samples = data
        samples.withUnsafeMutableBytes { raw in
            for frame in 0..<min(frameCount, max(0, length - offset)) {
                let progress = Float(offset + frame) / Float(length)
                let gain = rising ? progress : 1 - progress
                for channel in 0..<channels {
                    let byte = (frame * channels + channel) * MemoryLayout<Float>.size
                    let sample = raw.loadUnaligned(fromByteOffset: byte, as: Float.self)
                    raw.storeBytes(of: sample * gain, toByteOffset: byte, as: Float.self)
                }
            }
        }
        return PCMChunk(data: samples, frameCount: frameCount, sampleRate: sampleRate, channels: channels)
    }
}

/// Why the output suggests that queued audio should be flushed.
enum PCMOutputFlushReason: Sendable {
    /// The output flushed itself at the given time.
    case wasFlushedAutomatically(at: CMTime)
    /// The output configuration changed.
    case outputConfigurationChanged
}

/// The result of enqueueing one sample buffer.
enum PCMOutputEnqueueResult: Sendable {
    /// The buffer was accepted.
    case enqueued
    /// The buffer was accepted, but the output suggests a flush.
    case flushSuggested([PCMOutputFlushReason])
    /// The buffer was discarded because the output flushed.
    case cancelled
    /// The output failed.
    case failed(HSError)
}

/// An unsolicited event from the output.
enum PCMOutputEvent: Sendable {
    /// The output flushed itself at the given time.
    case wasFlushedAutomatically(at: CMTime)
    /// The output configuration changed.
    case outputConfigurationChanged
    /// The output failed.
    case failed(HSError)
}

/// A queue of PCM sample buffers that plays at a controlled rate.
protocol PCMOutput: Sendable {
    /// Events the output reports on its own.
    var events: AsyncStream<PCMOutputEvent> { get }
    /// Enqueues one ready sample buffer.
    func enqueue(_ buffer: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>) async -> PCMOutputEnqueueResult
    /// Drops all queued audio.
    func flush() async
    /// Drops queued audio at or after a timeline time, keeping what plays before it.
    ///
    /// - Parameter time: The timeline time from which to drop.
    /// - Returns: Whether the output flushed; false when it could not and the audio remains queued.
    func flush(from time: CMTime) async -> Bool
    /// Recreates the output after a failure.
    func rebuild() async
    /// Sets the playback rate, positioning the clock when needed.
    func setRate(_ rate: Double, at time: CMTime) async
    /// The current playback clock time.
    func currentTime() async -> CMTime
}

/// Builds ready CoreMedia sample buffers for PCM chunks.
final class SampleBufferBuilder {
    private var cachedFormat: PCMFormat?
    private var cachedDescription: CMAudioFormatDescription?

    /// Creates a builder with no cached format.
    init() {}

    /// Forgets the cached format description.
    func reset() {
        cachedFormat = nil
        cachedDescription = nil
    }

    /// Builds a sample buffer for a PCM chunk.
    ///
    /// - Parameters:
    ///   - data: Interleaved float samples.
    ///   - frameCount: The number of sample frames in `data`.
    ///   - format: The sample layout.
    ///   - presentationTimeStamp: The timestamps of the first sample.
    /// - Returns: A ready sample buffer carrying `data`.
    /// - Throws: `HSError.decoding` when CoreMedia rejects the buffer.
    func makeReadyBuffer(
        data: Data,
        frameCount: Int,
        format: PCMFormat,
        presentationTimeStamp: CMTime
    ) throws -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent> {
        let description = try formatDescription(for: format)
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: CMBlockBufferFlags(kCMBlockBufferAssureMemoryNowFlag),
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == noErr, let blockBuffer else {
            throw HSError.decoding
        }
        let copyStatus = data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return noErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: data.count
            )
        }
        guard copyStatus == noErr else {
            throw HSError.decoding
        }
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: description,
            sampleCount: frameCount,
            presentationTimeStamp: presentationTimeStamp,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            throw HSError.decoding
        }
        return CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: sampleBuffer)
    }

    /// Returns the cached or newly created format description for `format`.
    private func formatDescription(for format: PCMFormat) throws -> CMAudioFormatDescription {
        if cachedFormat == format, let cachedDescription {
            return cachedDescription
        }
        var streamDescription = format.streamDescription
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &streamDescription,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &description
        )
        guard status == noErr, let description else {
            throw HSError.decoding
        }
        cachedFormat = format
        cachedDescription = description
        return description
    }
}

/// The real output: an `AVSampleBufferRenderSynchronizer` clock and an
/// `AVSampleBufferAudioRenderer` fed through its sample-buffer receiver.
actor SampleBufferOutput: PCMOutput {
    /// Events the output reports on its own.
    nonisolated let events: AsyncStream<PCMOutputEvent>

    private let continuation: AsyncStream<PCMOutputEvent>.Continuation
    private var synchronizer: AVSampleBufferRenderSynchronizer
    private var renderer: AVSampleBufferAudioRenderer
    private var receiver: AVSampleBufferAudioRenderer.Receiver
    private var observerTask: Task<Void, Never>?
    private var needsRebuild = false

    /// Creates the output and adds its renderer to the synchronizer.
    init() {
        let (stream, continuation) = AsyncStream<PCMOutputEvent>.makeStream()
        events = stream
        self.continuation = continuation
        let objects = Self.makeObjects()
        synchronizer = objects.synchronizer
        renderer = objects.renderer
        receiver = objects.receiver
    }

    /// Creates the synchronizer, renderer and receiver as one set.
    private static func makeObjects() -> (
        synchronizer: AVSampleBufferRenderSynchronizer,
        renderer: AVSampleBufferAudioRenderer,
        receiver: AVSampleBufferAudioRenderer.Receiver
    ) {
        let synchronizer = AVSampleBufferRenderSynchronizer()
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        let renderer = AVSampleBufferAudioRenderer()
        let receiver = synchronizer.sampleBufferReceiver(adding: renderer)
        return (synchronizer, renderer, receiver)
    }

    /// Enqueues one ready sample buffer.
    func enqueue(_ buffer: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>) async -> PCMOutputEnqueueResult {
        ensureObserver()
        do {
            let result = try await receiver.enqueue(buffer)
            switch result {
            case .enqueued:
                return .enqueued
            case .enqueuedWithSuggestedFlush(let reasons):
                return .flushSuggested(reasons.map { reason in
                    switch reason {
                    case .wasFlushedAutomatically(let time):
                        return .wasFlushedAutomatically(at: time)
                    case .outputConfigurationChanged:
                        return .outputConfigurationChanged
                    @unknown default:
                        return .outputConfigurationChanged
                    }
                })
            case .cancelledDueToFlush:
                return .cancelled
            case .cancelledDueToError:
                needsRebuild = true
                return .failed(.invalid(detail: "The audio output failed."))
            @unknown default:
                needsRebuild = true
                return .failed(.invalid(detail: "The audio output failed."))
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            needsRebuild = true
            return .failed(.invalid(detail: "The audio output failed."))
        }
    }

    /// Drops all queued audio, recreating the output first when it failed.
    func flush() async {
        if needsRebuild {
            await rebuild()
        }
        ensureObserver()
        receiver.flush()
    }

    /// Drops queued audio at or after a timeline time.
    ///
    /// - Parameter time: The timeline time from which to drop.
    /// - Returns: True when the audio before the time stayed queued; false after a rebuild,
    ///   because the rebuilt output holds nothing.
    func flush(from time: CMTime) async -> Bool {
        if needsRebuild {
            await rebuild()
            return false
        }
        ensureObserver()
        return await receiver.flush(fromSourceTime: time)
    }

    /// Replaces the synchronizer, renderer and receiver after a failure.
    func rebuild() async {
        observerTask?.cancel()
        observerTask = nil
        let objects = Self.makeObjects()
        synchronizer = objects.synchronizer
        renderer = objects.renderer
        receiver = objects.receiver
        needsRebuild = false
    }

    /// Sets the playback rate.
    func setRate(_ rate: Double, at time: CMTime) async {
        synchronizer.setRate(Float(rate), time: time)
    }

    /// The synchronizer's current time.
    func currentTime() async -> CMTime {
        synchronizer.currentTime()
    }

    /// Starts observing the receiver's rendering events once.
    private func ensureObserver() {
        guard observerTask == nil else { return }
        observerTask = Task { [weak self] in
            await self?.observeRenderingEvents()
        }
    }

    /// Translates receiver rendering events into output events.
    private func observeRenderingEvents() async {
        guard !Task.isCancelled else { return }
        let current = receiver
        for await event in current.renderingEventsAfterFinishedEnqueuing {
            if Task.isCancelled { return }
            switch event {
            case .wasFlushedAutomatically(let time):
                continuation.yield(.wasFlushedAutomatically(at: time))
            case .outputConfigurationChanged:
                continuation.yield(.outputConfigurationChanged)
            case .failed:
                needsRebuild = true
                continuation.yield(.failed(.invalid(detail: "The audio output failed.")))
            @unknown default:
                break
            }
        }
    }
}

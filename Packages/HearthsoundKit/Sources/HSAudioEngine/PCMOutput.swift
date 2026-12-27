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
    private let synchronizer: AVSampleBufferRenderSynchronizer
    private let renderer: AVSampleBufferAudioRenderer
    private let receiver: AVSampleBufferAudioRenderer.Receiver
    private var observerTask: Task<Void, Never>?

    /// Creates the output and adds its renderer to the synchronizer.
    init() {
        let (stream, continuation) = AsyncStream<PCMOutputEvent>.makeStream()
        events = stream
        self.continuation = continuation
        let synchronizer = AVSampleBufferRenderSynchronizer()
        let renderer = AVSampleBufferAudioRenderer()
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        self.synchronizer = synchronizer
        self.renderer = renderer
        receiver = synchronizer.sampleBufferReceiver(adding: renderer)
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
                return .failed(.decoding)
            @unknown default:
                return .failed(.decoding)
            }
        } catch {
            return .failed(.decoding)
        }
    }

    /// Drops all queued audio.
    func flush() async {
        ensureObserver()
        receiver.flush()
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
        for await event in receiver.renderingEventsAfterFinishedEnqueuing {
            switch event {
            case .wasFlushedAutomatically(let time):
                continuation.yield(.wasFlushedAutomatically(at: time))
            case .outputConfigurationChanged:
                continuation.yield(.outputConfigurationChanged)
            case .failed:
                continuation.yield(.failed(.decoding))
            @unknown default:
                break
            }
        }
    }
}

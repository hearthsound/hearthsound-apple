// SPDX-License-Identifier: MPL-2.0
// Decoders: random-access and streaming decoders producing PCM chunks.
import AudioToolbox
import AVFoundation
import Foundation
import HSModel
import HSPlayback

/// The PCM decoding interface consumed by the engine's decode thread.
protocol PCMDecoding: AnyObject {
    /// The output PCM layout once known.
    var format: PCMFormat? { get }
    /// The source duration once known.
    var duration: TimeInterval? { get }
    /// Decodes the next chunk of at most `maxFrames` frames, or nil at the end.
    func nextChunk(maxFrames: Int) throws -> PCMChunk?
    /// Releases the decoder's resources.
    func close()
}

/// A lock-protected box carrying the first error a source callback observed.
final class SourceErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: HSError?

    /// Records an error unless one was already recorded.
    func set(_ error: HSError) {
        lock.lock()
        if value == nil {
            value = error
        }
        lock.unlock()
    }

    /// The first recorded error.
    var error: HSError? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Lock-protected decoder progress shared between the decode thread and engine.
final class DecoderProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var consumed: Int64 = 0
    private var frames: Int64 = 0

    /// Updates the bytes consumed and valid frames decoded.
    func update(consumed: Int64, frames: Int64) {
        lock.lock()
        self.consumed = consumed
        self.frames = frames
        lock.unlock()
    }

    /// How many source bytes the decoder has read.
    var bytesConsumed: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return consumed
    }

    /// How many valid audio frames the decoder has produced from the source start.
    var decodedFrames: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}

// MARK: - Random access decoding

/// A decoder for random-access sources, backed by an `AudioFile` and an
/// `ExtAudioFile` that converts the file to interleaved 32-bit float PCM.
final class RandomAccessDecoder: PCMDecoding, @unchecked Sendable {
    private let source: any ByteSource
    private let isCancelled: @Sendable () -> Bool
    private let errorBox = SourceErrorBox()
    private var file: AudioFileID?
    private var extFile: ExtAudioFileRef?
    private var sampleRate: Double = 0
    private var channels: Int = 0
    private var fileDuration: TimeInterval?
    private var lengthFrames: Int64 = 0
    private var framesRemaining: Int64 = 0
    private var finished = false
    private var closed = false

    /// The output PCM layout.
    var format: PCMFormat? {
        guard sampleRate > 0, channels > 0 else { return nil }
        return PCMFormat(sampleRate: sampleRate, channels: channels)
    }

    /// The source duration in seconds.
    var duration: TimeInterval? {
        fileDuration
    }

    /// Opens a random-access source and positions it at `seconds`.
    ///
    /// - Parameters:
    ///   - source: The random-access encoded source.
    ///   - seconds: The source-relative start position in seconds.
    ///   - isCancelled: Whether the decoder should stop blocked reads.
    /// - Throws: The source's `HSError`, or `HSError.decoding` when the file cannot be opened.
    init(
        source: any ByteSource,
        startingAt seconds: TimeInterval,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) throws {
        self.source = source
        self.isCancelled = isCancelled
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        var audioFile: AudioFileID?
        let openStatus = AudioFileOpenWithCallbacks(
            opaque,
            audioFileReadCallback,
            nil,
            audioFileGetSizeCallback,
            nil,
            0,
            &audioFile
        )
        try check(openStatus)
        guard let audioFile else { throw HSError.decoding }
        file = audioFile
        do {
            try configure(extAudioFileFor: audioFile, startingAt: seconds)
        } catch {
            close()
            throw error
        }
    }

    /// Wraps the audio file, reads its format and seeks to the start position.
    private func configure(extAudioFileFor audioFile: AudioFileID, startingAt seconds: TimeInterval) throws {
        var ext: ExtAudioFileRef?
        try check(ExtAudioFileWrapAudioFileID(audioFile, false, &ext))
        guard let ext else { throw HSError.decoding }
        extFile = ext

        var fileFormat = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileDataFormat, &size, &fileFormat))
        guard fileFormat.mSampleRate > 0, fileFormat.mChannelsPerFrame > 0 else {
            throw HSError.decoding
        }
        sampleRate = fileFormat.mSampleRate
        channels = Int(fileFormat.mChannelsPerFrame)

        var client = PCMFormat(sampleRate: sampleRate, channels: channels).streamDescription
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(ExtAudioFileSetProperty(ext, kExtAudioFileProperty_ClientDataFormat, size, &client))

        var frames: Int64 = 0
        size = UInt32(MemoryLayout<Int64>.size)
        try check(ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileLengthFrames, &size, &frames))
        let lengthFromFile = max(0, frames)
        var leadTrim: Int64 = 0
        var tailTrim: Int64 = 0
        if fileFormat.mFormatID == kAudioFormatMPEGLayer3, let gapless = mp3GaplessInfo() {
            if gapless.delay + gapless.padding < lengthFromFile {
                leadTrim = gapless.delay
                tailTrim = gapless.padding
            }
        }
        lengthFrames = max(0, lengthFromFile - leadTrim - tailTrim)
        framesRemaining = lengthFrames
        fileDuration = Double(lengthFrames) / sampleRate

        let trimmedSeconds = max(0, Int64((seconds * sampleRate).rounded()))
        let target = leadTrim + trimmedSeconds
        if target >= leadTrim + lengthFrames {
            finished = true
            framesRemaining = 0
        } else if target > 0 {
            let seekStatus = ExtAudioFileSeek(ext, target)
            if seekStatus != noErr {
                if leadTrim > 0 {
                    lengthFrames = lengthFromFile
                    framesRemaining = lengthFrames
                    fileDuration = Double(lengthFrames) / sampleRate
                    let plainTarget = trimmedSeconds
                    if plainTarget >= lengthFrames {
                        finished = true
                        framesRemaining = 0
                    } else {
                        try check(ExtAudioFileSeek(ext, plainTarget))
                        framesRemaining = lengthFrames - plainTarget
                    }
                } else {
                    try check(seekStatus)
                }
            } else {
                framesRemaining = lengthFrames - trimmedSeconds
            }
        }
    }

    /// Reads the Xing/Info header's LAME extension to find MP3 encoder delay and padding.
    ///
    /// - Returns: The delay and padding frame counts when the extension is present.
    private func mp3GaplessInfo() -> (delay: Int64, padding: Int64)? {
        let capacity = 4096
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: capacity, alignment: 1)
        defer { buffer.deallocate() }
        guard let base = buffer.baseAddress else { return nil }
        var headerTotal = 0
        while headerTotal < 10 {
            let piece = UnsafeMutableRawBufferPointer(
                start: base.advanced(by: headerTotal),
                count: 10 - headerTotal
            )
            let count: Int
            do {
                count = try source.read(at: Int64(headerTotal), into: piece, isCancelled: isCancelled)
            } catch {
                break
            }
            if count <= 0 { break }
            headerTotal += count
        }
        guard headerTotal >= 10 else { return nil }
        let header = Array(UnsafeRawBufferPointer(start: base, count: 10))
        var startOffset: Int64 = 0
        var total = headerTotal
        if header[0] == 0x49, header[1] == 0x44, header[2] == 0x33 {
            let size = (Int64(header[6] & 0x7F) << 21)
                | (Int64(header[7] & 0x7F) << 14)
                | (Int64(header[8] & 0x7F) << 7)
                | Int64(header[9] & 0x7F)
            startOffset = 10 + size + ((header[5] & 0x10) != 0 ? 10 : 0)
            total = 0
        }
        while total < capacity {
            let piece = UnsafeMutableRawBufferPointer(start: base.advanced(by: total), count: capacity - total)
            let count: Int
            do {
                count = try source.read(at: startOffset + Int64(total), into: piece, isCancelled: isCancelled)
            } catch {
                break
            }
            if count <= 0 {
                break
            }
            total += count
        }
        guard total >= 24 else { return nil }
        let bytes = Array(UnsafeRawBufferPointer(start: base, count: total))
        let xing: [UInt8] = [0x58, 0x69, 0x6E, 0x67]
        let info: [UInt8] = [0x49, 0x6E, 0x66, 0x6F]
        var searchStart = 0
        while searchStart + 4 <= bytes.count {
            guard let tagOffset = Self.findTag(in: bytes, tags: [xing, info], from: searchStart) else {
                return nil
            }
            searchStart = tagOffset + 4
            guard tagOffset + 8 <= bytes.count else { return nil }
            let flags = (UInt32(bytes[tagOffset + 4]) << 24)
                | (UInt32(bytes[tagOffset + 5]) << 16)
                | (UInt32(bytes[tagOffset + 6]) << 8)
                | UInt32(bytes[tagOffset + 7])
            guard flags & 0x0F != 0 else { continue }
            var offset = tagOffset + 8
            if flags & 0x01 != 0 { offset += 4 }
            if flags & 0x02 != 0 { offset += 4 }
            if flags & 0x04 != 0 { offset += 100 }
            if flags & 0x08 != 0 { offset += 4 }
            guard offset + 24 <= bytes.count else { continue }
            var printable = true
            for index in 0..<9 where bytes[offset + index] < 0x20 || bytes[offset + index] > 0x7E {
                printable = false
                break
            }
            guard printable else { continue }
            let b21 = Int64(bytes[offset + 21])
            let b22 = Int64(bytes[offset + 22])
            let b23 = Int64(bytes[offset + 23])
            let delay = (b21 << 4) | (b22 >> 4)
            let padding = ((b22 & 0x0F) << 8) | b23
            guard delay + padding > 0, delay <= 8192, padding <= 8192 else { continue }
            return (delay, padding)
        }
        return nil
    }

    /// Finds the next occurrence of one of the tags in the byte array.
    private static func findTag(in bytes: [UInt8], tags: [[UInt8]], from start: Int) -> Int? {
        guard start + 4 <= bytes.count else { return nil }
        var index = start
        while index + 4 <= bytes.count {
            for tag in tags where bytes[index] == tag[0] {
                if bytes[index + 1] == tag[1], bytes[index + 2] == tag[2], bytes[index + 3] == tag[3] {
                    return index
                }
            }
            index += 1
        }
        return nil
    }

    /// Reads and converts the next chunk of PCM.
    func nextChunk(maxFrames: Int) throws -> PCMChunk? {
        guard !closed, !finished, let extFile, framesRemaining > 0 else { return nil }
        let frames = UInt32(max(1, min(Int64(maxFrames), framesRemaining)))
        let bytesPerFrame = channels * MemoryLayout<Float>.size
        let capacity = Int(frames) * bytesPerFrame
        var data = Data(count: capacity)
        var list = AudioBufferList()
        list.mNumberBuffers = 1
        var frameCount = frames
        let status = data.withUnsafeMutableBytes { raw -> OSStatus in
            list.mBuffers = AudioBuffer(
                mNumberChannels: UInt32(channels),
                mDataByteSize: UInt32(capacity),
                mData: raw.baseAddress
            )
            return ExtAudioFileRead(extFile, &frameCount, &list)
        }
        try check(status)
        if frameCount == 0 {
            finished = true
            return nil
        }
        framesRemaining -= Int64(frameCount)
        if framesRemaining <= 0 {
            finished = true
        }
        let used = Int(frameCount) * bytesPerFrame
        if used < data.count {
            data = Data(data.prefix(used))
        }
        return PCMChunk(
            data: data,
            frameCount: Int(frameCount),
            sampleRate: sampleRate,
            channels: channels
        )
    }

    /// Disposes the audio file handles.
    func close() {
        guard !closed else { return }
        closed = true
        finished = true
        if let extFile {
            ExtAudioFileDispose(extFile)
            self.extFile = nil
        }
        if let file {
            AudioFileClose(file)
            self.file = nil
        }
    }

    /// Throws the source's stored error, or `HSError.decoding`, on a non-zero status.
    private func check(_ status: OSStatus) throws {
        guard status != noErr else { return }
        if let error = errorBox.error {
            throw error
        }
        throw HSError.decoding
    }

    /// Serves an `AudioFile` read callback from the byte source.
    fileprivate func handleRead(
        position: Int64,
        requestCount: UInt32,
        buffer: UnsafeMutableRawPointer,
        actualCount: UnsafeMutablePointer<UInt32>
    ) -> OSStatus {
        guard position >= 0 else {
            errorBox.set(.decoding)
            actualCount.pointee = 0
            return -1
        }
        let target = Int(requestCount)
        var total = 0
        while total < target {
            let destination = UnsafeMutableRawBufferPointer(
                start: buffer.advanced(by: total),
                count: target - total
            )
            do {
                let count = try source.read(
                    at: position + Int64(total),
                    into: destination,
                    isCancelled: isCancelled
                )
                if count <= 0 {
                    break
                }
                total += count
            } catch let error as HSError {
                errorBox.set(error)
                actualCount.pointee = 0
                return -1
            } catch {
                errorBox.set(.decoding)
                actualCount.pointee = 0
                return -1
            }
        }
        actualCount.pointee = UInt32(total)
        return noErr
    }

    /// Serves an `AudioFile` size callback from the byte source.
    fileprivate func handleGetSize() -> Int64 {
        do {
            return try source.length()
        } catch let error as HSError {
            errorBox.set(error)
            return 0
        } catch {
            errorBox.set(.decoding)
            return 0
        }
    }
}

/// The `AudioFile` read callback trampoline.
private func audioFileReadCallback(
    _ clientData: UnsafeMutableRawPointer,
    _ position: Int64,
    _ requestCount: UInt32,
    _ buffer: UnsafeMutableRawPointer,
    _ actualCount: UnsafeMutablePointer<UInt32>
) -> OSStatus {
    let decoder = Unmanaged<RandomAccessDecoder>.fromOpaque(clientData).takeUnretainedValue()
    return decoder.handleRead(
        position: position,
        requestCount: requestCount,
        buffer: buffer,
        actualCount: actualCount
    )
}

/// The `AudioFile` size callback trampoline.
private func audioFileGetSizeCallback(_ clientData: UnsafeMutableRawPointer) -> Int64 {
    let decoder = Unmanaged<RandomAccessDecoder>.fromOpaque(clientData).takeUnretainedValue()
    return decoder.handleGetSize()
}

// MARK: - Streaming decoding

/// Parses Ogg page headers from a growing byte stream to track granule positions.
private struct OggPageScanner {
    private var remainder = Data()
    private var disabled = false
    /// The highest granule position seen on a completed page.
    private(set) var lastGranule: Int64?
    /// Whether a page with the end-of-stream flag was seen.
    private(set) var sawEndOfStream = false

    /// Feeds bytes read from the source and consumes every complete page.
    mutating func feed(_ bytes: UnsafeRawBufferPointer) {
        guard !disabled else { return }
        remainder.append(contentsOf: bytes)
        while remainder.count >= 4 {
            guard remainder[0] == 0x4F, remainder[1] == 0x67,
                  remainder[2] == 0x67, remainder[3] == 0x53 else {
                disabled = true
                remainder = Data()
                return
            }
            guard remainder.count >= 27 else { return }
            let headerType = remainder[5]
            var granuleBits: UInt64 = 0
            for index in 0..<8 {
                granuleBits |= UInt64(remainder[6 + index]) << (8 * UInt64(index))
            }
            let granule = Int64(bitPattern: granuleBits)
            let segmentCount = Int(remainder[26])
            let headerEnd = 27 + segmentCount
            guard remainder.count >= headerEnd else { return }
            var bodySize = 0
            for index in 0..<segmentCount {
                bodySize += Int(remainder[27 + index])
            }
            let pageSize = headerEnd + bodySize
            guard remainder.count >= pageSize else { return }
            if granule >= 0 {
                lastGranule = max(lastGranule ?? 0, granule)
            }
            if headerType & 0x04 != 0 {
                sawEndOfStream = true
            }
            remainder = Data(remainder.dropFirst(pageSize))
        }
    }
}

/// A decoder for linear sources, backed by an `AudioFileStream` parser and an
/// `AVAudioConverter` that converts parsed packets to interleaved float PCM.
final class StreamDecoder: PCMDecoding, @unchecked Sendable {
    private struct Packet {
        let data: Data
        let variableFrames: UInt32
    }

    private let source: any ByteSource
    private let isCancelled: @Sendable () -> Bool
    private let progress: DecoderProgress
    private let skipSeconds: TimeInterval
    private var streamID: AudioFileStreamID?
    private var fileASBD = AudioStreamBasicDescription()
    private var inputFormat: AVAudioFormat?
    private var outputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var magicCookie: Data?
    private var sampleRate: Double = 0
    private var channels: Int = 0
    private var formatReady = false
    private var readyToProducePackets = false
    private var formatFailure: HSError?

    private var packets: [Packet] = []
    private var packetCursor = 0
    private var heldInputBuffer: AVAudioCompressedBuffer?
    private var sourcePosition: Int64 = 0
    private var sourceEnded = false
    private var flushedParser = false
    private var converterDrained = false
    private var closed = false

    private var primingFrames: Int64 = 0
    private var validFrames: Int64 = Int64.max
    private var skipFrames: Int64 = 0
    private var totalOutputFrames: Int64 = 0
    private var decodedFrameCount: Int64 = 0
    private var pcmAccumulator = Data()
    private var accumulatedFrames = 0
    private var oggScanner = OggPageScanner()
    private var opusPreSkip: Int64 = 0
    private var isOpus = false

    /// The Opus decoder lookahead in samples at 48 kHz that AVAudioConverter
    /// drops on its own; the remainder of the OpusHead pre-skip is trimmed here.
    private static let opusConverterDelayFrames: Int64 = 120

    /// The output PCM layout once the data format is known.
    var format: PCMFormat? {
        guard sampleRate > 0, channels > 0 else { return nil }
        return PCMFormat(sampleRate: sampleRate, channels: channels)
    }

    /// Streaming decoders only learn their duration when the source ends.
    var duration: TimeInterval? { nil }

    /// Creates a streaming decoder, optionally skipping a start position.
    ///
    /// - Parameters:
    ///   - source: The linear encoded source.
    ///   - skipSeconds: Valid audio seconds to decode and discard from the start.
    ///   - progress: Shared progress for reachability estimates.
    ///   - isCancelled: Whether the decoder should stop blocked reads.
    /// - Throws: `HSError.decoding` when the parser cannot be created.
    init(
        source: any ByteSource,
        skipSeconds: TimeInterval,
        progress: DecoderProgress,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) throws {
        self.source = source
        self.isCancelled = isCancelled
        self.skipSeconds = max(0, skipSeconds)
        self.progress = progress
        var identifier: AudioFileStreamID?
        let clientData = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioFileStreamOpen(
            clientData,
            streamPropertyCallback,
            streamPacketsCallback,
            0,
            &identifier
        )
        guard status == noErr, let identifier else {
            throw HSError.decoding
        }
        streamID = identifier
    }

    /// Reads and parses source bytes until a PCM chunk is ready, or nil at the end.
    func nextChunk(maxFrames: Int) throws -> PCMChunk? {
        guard !closed else { return nil }
        let chunkFrames = max(1, min(maxFrames, 16384))
        while true {
            if let failure = formatFailure {
                throw failure
            }
            if accumulatedFrames >= chunkFrames {
                return emitChunk(frames: chunkFrames)
            }
            if converter == nil {
                if readyToProducePackets && formatReady {
                    configureConverter()
                }
                if converter != nil {
                    continue
                }
                if sourceEnded && flushedParser {
                    throw formatFailure ?? HSError.decoding
                }
                _ = try readAndParseSource()
                continue
            }
            if converterDrained {
                if accumulatedFrames > 0 {
                    return emitChunk(frames: accumulatedFrames)
                }
                return nil
            }
            if packetCursor < packets.count || (sourceEnded && flushedParser) {
                _ = try decodeStep()
                if accumulatedFrames >= chunkFrames {
                    return emitChunk(frames: chunkFrames)
                }
                if converterDrained {
                    if accumulatedFrames > 0 {
                        return emitChunk(frames: accumulatedFrames)
                    }
                    return nil
                }
                if packetCursor >= packets.count && !(sourceEnded && flushedParser) {
                    _ = try readAndParseSource()
                }
                continue
            }
            if !(try readAndParseSource()) && converter == nil {
                throw formatFailure ?? HSError.decoding
            }
        }
    }

    /// Closes the parser and releases conversion buffers.
    func close() {
        guard !closed else { return }
        closed = true
        if let streamID {
            AudioFileStreamClose(streamID)
            self.streamID = nil
        }
        converter = nil
        inputFormat = nil
        outputFormat = nil
        heldInputBuffer = nil
        packets.removeAll()
        pcmAccumulator.removeAll()
        accumulatedFrames = 0
    }

    /// Creates the converter once the parser has reported the data format.
    private func configureConverter() {
        guard converter == nil, readyToProducePackets, formatReady, formatFailure == nil else {
            return
        }
        guard sampleRate > 0, channels > 0 else {
            formatFailure = .decoding
            return
        }
        if skipSeconds > 0 && skipFrames == 0 {
            skipFrames = Int64((skipSeconds * sampleRate).rounded())
        }
        var asbd = fileASBD
        guard let input = AVAudioFormat(streamDescription: &asbd) else {
            formatFailure = .decoding
            return
        }
        guard let output = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: true
        ) else {
            formatFailure = .decoding
            return
        }
        guard let created = AVAudioConverter(from: input, to: output) else {
            formatFailure = .decoding
            return
        }
        if let magicCookie, !magicCookie.isEmpty {
            created.magicCookie = magicCookie
        }
        inputFormat = input
        outputFormat = output
        converter = created
    }

    /// Reads one buffer from the source and feeds it to the parser.
    ///
    /// - Returns: True when bytes or the end-of-stream marker were processed.
    private func readAndParseSource() throws -> Bool {
        guard let streamID else { throw HSError.decoding }
        if sourceEnded {
            if !flushedParser {
                let status = AudioFileStreamParseBytes(streamID, 0, nil, [])
                flushedParser = true
                try checkParseStatus(status)
                return true
            }
            return false
        }
        let capacity = 32 * 1024
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: capacity, alignment: 1)
        defer { buffer.deallocate() }
        let count: Int
        do {
            count = try source.read(at: sourcePosition, into: buffer, isCancelled: isCancelled)
        } catch let error as HSError {
            throw error
        } catch {
            throw HSError.decoding
        }
        if count <= 0 {
            sourceEnded = true
            updateOpusGranuleTrim()
            let status = AudioFileStreamParseBytes(streamID, 0, nil, [])
            flushedParser = true
            try checkParseStatus(status)
            return true
        }
        sourcePosition += Int64(count)
        let raw = UnsafeRawBufferPointer(rebasing: buffer[..<count])
        oggScanner.feed(raw)
        updateOpusGranuleTrim()
        let status = AudioFileStreamParseBytes(streamID, UInt32(count), raw.baseAddress, [])
        try checkParseStatus(status)
        publishProgress()
        return true
    }

    /// Throws a recorded format failure or `HSError.decoding` for a parser status.
    private func checkParseStatus(_ status: OSStatus) throws {
        if let failure = formatFailure {
            throw failure
        }
        guard status == noErr else { throw HSError.decoding }
    }

    /// Runs one conversion step, appending any produced frames.
    ///
    /// - Returns: True when the converter produced frames.
    @discardableResult
    private func decodeStep() throws -> Bool {
        guard let converter, let outputFormat else { return false }
        let capacity: AVAudioFrameCount = 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw HSError.decoding
        }
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { [self] _, outStatus in
            self.nextInputBuffer(outStatus: outStatus)
        }
        heldInputBuffer = nil
        if let failure = formatFailure {
            throw failure
        }
        if status == .error {
            throw HSError.decoding
        }
        let frames = Int(output.frameLength)
        if frames > 0 {
            appendDecoded(output, frames: frames)
        }
        if status == .endOfStream {
            converterDrained = true
        } else if frames == 0 && packets.isEmpty && sourceEnded && flushedParser {
            converterDrained = true
        }
        return frames > 0
    }

    /// Supplies the next compressed packet batch to the converter.
    private func nextInputBuffer(outStatus: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        if packetCursor < packets.count {
            do {
                let (buffer, consumed) = try makeCompressedBuffer(
                    from: packetCursor,
                    limit: packets.count - packetCursor
                )
                packetCursor += consumed
                if packetCursor >= packets.count {
                    packets.removeAll(keepingCapacity: true)
                    packetCursor = 0
                }
                heldInputBuffer = buffer
                outStatus.pointee = .haveData
                return buffer
            } catch let error as HSError {
                formatFailure = error
                outStatus.pointee = .endOfStream
                return nil
            } catch {
                formatFailure = .decoding
                outStatus.pointee = .endOfStream
                return nil
            }
        }
        if sourceEnded && flushedParser {
            outStatus.pointee = .endOfStream
        } else {
            outStatus.pointee = .noDataNow
        }
        return nil
    }

    /// Copies up to 64 pending packets into a compressed buffer.
    private func makeCompressedBuffer(from start: Int, limit: Int) throws -> (AVAudioCompressedBuffer, Int) {
        guard let inputFormat else { throw HSError.decoding }
        let count = min(limit, 64)
        var totalBytes = 0
        var maximumPacket = 0
        for index in start..<(start + count) {
            let size = packets[index].data.count
            totalBytes += size
            maximumPacket = max(maximumPacket, size)
        }
        guard totalBytes > 0 else { throw HSError.decoding }
        let variable = fileASBD.mBytesPerPacket == 0
        let buffer: AVAudioCompressedBuffer
        if variable {
            buffer = AVAudioCompressedBuffer(
                format: inputFormat,
                packetCapacity: AVAudioPacketCount(count),
                maximumPacketSize: max(1, maximumPacket)
            )
        } else {
            buffer = AVAudioCompressedBuffer(
                format: inputFormat,
                packetCapacity: AVAudioPacketCount(count)
            )
        }
        buffer.packetCount = AVAudioPacketCount(count)
        buffer.byteLength = UInt32(totalBytes)
        let destination = buffer.data.assumingMemoryBound(to: UInt8.self)
        let descriptions = variable ? buffer.packetDescriptions : nil
        var offset = 0
        for index in 0..<count {
            let packet = packets[start + index]
            let size = packet.data.count
            packet.data.withUnsafeBytes { raw in
                if let base = raw.baseAddress, size > 0 {
                    destination.advanced(by: offset).update(
                        from: base.assumingMemoryBound(to: UInt8.self),
                        count: size
                    )
                }
            }
            if let descriptions {
                descriptions[index] = AudioStreamPacketDescription(
                    mStartOffset: Int64(offset),
                    mVariableFramesInPacket: packet.variableFrames,
                    mDataByteSize: UInt32(size)
                )
            }
            offset += size
        }
        return (buffer, count)
    }

    /// Copies the valid portion of converter output into the PCM accumulator.
    private func appendDecoded(_ buffer: AVAudioPCMBuffer, frames: Int) {
        let batchStart = totalOutputFrames
        totalOutputFrames += Int64(frames)
        let validEnd: Int64 = validFrames == Int64.max ? Int64.max : primingFrames + validFrames
        let droppedThrough = primingFrames + skipFrames
        let lower = max(batchStart, droppedThrough)
        let upper = min(totalOutputFrames, validEnd)
        if upper > lower, let samples = buffer.floatChannelData?[0] {
            let offsetFrames = Int(lower - batchStart)
            let countFrames = Int(upper - lower)
            let bytesPerFrame = channels * MemoryLayout<Float>.size
            let bytePointer = UnsafeRawPointer(samples)
                .assumingMemoryBound(to: UInt8.self)
                .advanced(by: offsetFrames * bytesPerFrame)
            pcmAccumulator.append(
                contentsOf: UnsafeBufferPointer(start: bytePointer, count: countFrames * bytesPerFrame)
            )
            accumulatedFrames += countFrames
        }
        let valid = max(0, min(totalOutputFrames, validEnd) - primingFrames)
        decodedFrameCount = valid
        publishProgress()
    }

    /// Removes and returns the next chunk from the accumulator.
    private func emitChunk(frames: Int) -> PCMChunk? {
        let bytesPerFrame = channels * MemoryLayout<Float>.size
        let byteCount = frames * bytesPerFrame
        guard byteCount > 0, pcmAccumulator.count >= byteCount else { return nil }
        let data = Data(pcmAccumulator.prefix(byteCount))
        pcmAccumulator = Data(pcmAccumulator.dropFirst(byteCount))
        accumulatedFrames = max(0, accumulatedFrames - frames)
        return PCMChunk(
            data: data,
            frameCount: frames,
            sampleRate: sampleRate,
            channels: channels
        )
    }

    /// Publishes source progress for reachability estimates.
    private func publishProgress() {
        progress.update(consumed: sourcePosition, frames: decodedFrameCount)
    }

    /// Reads the current data format into `fileASBD`.
    private func readDataFormat() {
        guard let streamID else { return }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioFileStreamGetProperty(streamID, kAudioFileStreamProperty_DataFormat, &size, &asbd)
        guard status == noErr, asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 else { return }
        fileASBD = asbd
        sampleRate = asbd.mSampleRate
        channels = Int(asbd.mChannelsPerFrame)
        formatReady = true
    }

    /// Reads and stores the magic cookie when the parser provides one.
    private func readMagicCookie() {
        guard let streamID else { return }
        var size: UInt32 = 0
        let infoStatus = AudioFileStreamGetPropertyInfo(
            streamID,
            kAudioFileStreamProperty_MagicCookieData,
            &size,
            nil
        )
        guard infoStatus == noErr, size > 0 else { return }
        var data = Data(count: Int(size))
        let status = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return AudioFileStreamGetProperty(
                streamID,
                kAudioFileStreamProperty_MagicCookieData,
                &size,
                base
            )
        }
        guard status == noErr else { return }
        let cookie = Data(data.prefix(Int(size)))
        magicCookie = cookie
        if let converter, !cookie.isEmpty {
            converter.magicCookie = cookie
        }
        applyOpusPreSkipIfNeeded(cookie)
    }

    /// Reads packet table trim information when the parser provides it.
    private func readPacketTableInfo() {
        guard let streamID else { return }
        var info = AudioFilePacketTableInfo()
        var size = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
        let status = AudioFileStreamGetProperty(
            streamID,
            kAudioFileStreamProperty_PacketTableInfo,
            &size,
            &info
        )
        guard status == noErr else { return }
        if isOpus {
            return
        }
        if info.mPrimingFrames > 0 {
            primingFrames = Int64(info.mPrimingFrames)
        }
        if info.mNumberValidFrames > 0 {
            validFrames = Int64(info.mNumberValidFrames)
        }
    }

    /// Trims the OpusHead pre-skip and end padding using the Ogg granule position.
    private func applyOpusPreSkipIfNeeded(_ cookie: Data) {
        guard cookie.count >= 12 else { return }
        let signature = Array(cookie.prefix(8))
        guard signature == Array("OpusHead".utf8) else { return }
        isOpus = true
        let bytes = Array(cookie.prefix(12))
        opusPreSkip = Int64(bytes[10]) | (Int64(bytes[11]) << 8)
        if primingFrames == 0 {
            primingFrames = max(0, opusPreSkip - Self.opusConverterDelayFrames)
        }
        updateOpusGranuleTrim()
    }

    /// Caps Opus output at the final Ogg granule once the end of the stream is known.
    private func updateOpusGranuleTrim() {
        guard isOpus else { return }
        guard oggScanner.sawEndOfStream || sourceEnded, let granule = oggScanner.lastGranule else {
            return
        }
        guard granule > 0 else { return }
        validFrames = max(0, granule - opusPreSkip)
    }

    /// Handles a parser property notification.
    fileprivate func handleProperty(_ propertyID: AudioFileStreamPropertyID) {
        if propertyID == kAudioFileStreamProperty_DataFormat {
            readDataFormat()
        } else if propertyID == kAudioFileStreamProperty_MagicCookieData {
            readMagicCookie()
        } else if propertyID == kAudioFileStreamProperty_PacketTableInfo {
            readPacketTableInfo()
        } else if propertyID == kAudioFileStreamProperty_ReadyToProducePackets {
            readyToProducePackets = true
        }
        publishProgress()
    }

    /// Copies packets out of the parser's transient buffer.
    fileprivate func handlePackets(
        numberBytes: UInt32,
        numberPackets: UInt32,
        inputData: UnsafeRawPointer?,
        descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        let count = Int(numberPackets)
        guard count > 0 else { return }
        if let descriptions {
            _ = numberBytes
            for index in 0..<count {
                let description = descriptions[index]
                let size = Int(description.mDataByteSize)
                guard size > 0, let inputData else { continue }
                let start = Int(description.mStartOffset)
                let data = Data(bytes: inputData.advanced(by: start), count: size)
                packets.append(Packet(data: data, variableFrames: description.mVariableFramesInPacket))
            }
            return
        }
        guard let inputData else { return }
        let bytesPerPacket = Int(fileASBD.mBytesPerPacket)
        guard bytesPerPacket > 0 else { return }
        let totalBytes = Int(numberBytes)
        for index in 0..<count {
            let offset = index * bytesPerPacket
            guard offset + bytesPerPacket <= totalBytes else { break }
            let data = Data(bytes: inputData.advanced(by: offset), count: bytesPerPacket)
            packets.append(Packet(data: data, variableFrames: 0))
        }
    }
}

/// The `AudioFileStream` property callback trampoline.
private func streamPropertyCallback(
    _ clientData: UnsafeMutableRawPointer,
    _ streamID: AudioFileStreamID,
    _ propertyID: AudioFileStreamPropertyID,
    _ flags: UnsafeMutablePointer<AudioFileStreamPropertyFlags>
) {
    let decoder = Unmanaged<StreamDecoder>.fromOpaque(clientData).takeUnretainedValue()
    decoder.handleProperty(propertyID)
}

/// The `AudioFileStream` packets callback trampoline.
private func streamPacketsCallback(
    _ clientData: UnsafeMutableRawPointer,
    _ numberBytes: UInt32,
    _ numberPackets: UInt32,
    _ inputData: UnsafeRawPointer,
    _ packetDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
) {
    let decoder = Unmanaged<StreamDecoder>.fromOpaque(clientData).takeUnretainedValue()
    decoder.handlePackets(
        numberBytes: numberBytes,
        numberPackets: numberPackets,
        inputData: inputData,
        descriptions: packetDescriptions
    )
}

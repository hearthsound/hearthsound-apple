// SPDX-License-Identifier: MPL-2.0
// DecoderTests: fixture format coverage for the random-access and streaming decoders.
import AudioToolbox
import Foundation
import HSModel
@testable import HSAudioEngine
import XCTest

/// The result of decoding a complete source.
struct DecodedAudio {
    /// Total decoded frames.
    let frames: Int
    /// The chunks returned by the decoder.
    let chunks: [PCMChunk]
    /// The largest absolute sample value.
    let peak: Float

    /// The interleaved float samples of a mono decode.
    var monoFloats: [Float] {
        chunks.flatMap { chunk in
            chunk.data.withUnsafeBytes { raw in
                (0..<(chunk.data.count / MemoryLayout<Float>.size)).map { index in
                    raw.loadUnaligned(fromByteOffset: index * MemoryLayout<Float>.size, as: Float.self)
                }
            }
        }
    }
}

/// Decodes every chunk of a decoder and closes it.
func decodeAll(_ decoder: any PCMDecoding, maxFrames: Int = 4096) throws -> DecodedAudio {
    defer { decoder.close() }
    var chunks: [PCMChunk] = []
    var totalFrames = 0
    var peak: Float = 0
    while let chunk = try decoder.nextChunk(maxFrames: maxFrames) {
        chunks.append(chunk)
        totalFrames += chunk.frameCount
        chunk.data.withUnsafeBytes { raw in
            let sampleCount = chunk.data.count / MemoryLayout<Float>.size
            for index in 0..<sampleCount {
                let value = abs(raw.loadUnaligned(fromByteOffset: index * MemoryLayout<Float>.size, as: Float.self))
                if value > peak {
                    peak = value
                }
            }
        }
    }
    return DecodedAudio(frames: totalFrames, chunks: chunks, peak: peak)
}

/// Whether the platform's Audio Toolbox can open Ogg Vorbis natively.
private func platformSupportsVorbis(_ url: URL) -> Bool {
    var ext: ExtAudioFileRef?
    let status = ExtAudioFileOpenURL(url as CFURL, &ext)
    if status == noErr, let ext {
        ExtAudioFileDispose(ext)
        return true
    }
    return false
}

/// Tests for the audio decoders against the generated fixtures.
final class DecoderTests: XCTestCase {
    /// Every supported fixture decodes to its expected frame count and is audible.
    func testRandomAccessDecodesFixtureFormats() throws {
        let cases: [(name: String, rate: Double, frames: Int)] = [
            ("tone.flac", 44100, 132300),
            ("tone-128k.mp3", 44100, 132300),
            ("tone-aac.m4a", 44100, 132300),
            ("tone-alac.m4a", 44100, 132300),
            ("tone-opus.ogg", 48000, 144000),
            ("tone.wav", 44100, 132300),
            ("tone.aiff", 44100, 132300),
        ]
        for entry in cases {
            do {
                let data = try Fixtures.data(entry.name)
                let source = DataByteSource(data: data, isRandomAccess: true)
                let decoder = try RandomAccessDecoder(source: source, startingAt: 0)
                XCTAssertEqual(decoder.format?.sampleRate ?? 0, entry.rate, accuracy: 0.5, entry.name)
                XCTAssertEqual(decoder.format?.channels, 1, entry.name)
                let decoded = try decodeAll(decoder)
                XCTAssertEqual(decoded.frames, entry.frames, "\(entry.name) frames")
                XCTAssertGreaterThan(decoded.peak, 0.05, "\(entry.name) peak")
                XCTAssertLessThan(decoded.peak, 1.5, "\(entry.name) peak")
                XCTAssertEqual(decoder.duration ?? 0, Double(entry.frames) / entry.rate, accuracy: 0.25, entry.name)
            } catch {
                XCTFail("\(entry.name): \(error)")
            }
        }
    }

    /// Ogg Vorbis decodes where the platform supports it and fails cleanly
    /// with `.decoding` where it does not (iOS Audio Toolbox lacks Vorbis), so
    /// the playback controller can fall back to a server transcode.
    func testRandomAccessVorbisMatchesPlatformSupport() throws {
        let url = try Fixtures.url("tone-vorbis.ogg")
        let data = try Fixtures.data("tone-vorbis.ogg")
        let supported = platformSupportsVorbis(url)
        do {
            let decoder = try RandomAccessDecoder(
                source: DataByteSource(data: data, isRandomAccess: true),
                startingAt: 0
            )
            let decoded = try decodeAll(decoder)
            XCTAssertTrue(supported, "decoded Vorbis although the platform cannot open it")
            XCTAssertEqual(decoded.frames, 132300)
            XCTAssertEqual(decoder.format?.sampleRate ?? 0, 44100, accuracy: 0.5)
            XCTAssertEqual(decoder.format?.channels, 1)
            XCTAssertGreaterThan(decoded.peak, 0.05)
        } catch let error as HSError {
            XCTAssertFalse(supported, "platform supports Vorbis but the decoder failed: \(error)")
            XCTAssertEqual(error, .decoding)
        } catch {
            XCTFail("unexpected Vorbis error: \(error)")
        }
    }

    /// Seeking a lossless source matches decoding from the beginning.
    func testRandomAccessSeekMatchesFullDecode() throws {
        let data = try Fixtures.data("tone.flac")
        let full = try decodeAll(
            try RandomAccessDecoder(source: DataByteSource(data: data, isRandomAccess: true), startingAt: 0)
        )
        XCTAssertEqual(full.frames, 132300)

        let start = 1.5
        let seeked = try decodeAll(
            try RandomAccessDecoder(source: DataByteSource(data: data, isRandomAccess: true), startingAt: start)
        )
        let targetFrame = Int((start * 44100).rounded())
        XCTAssertEqual(seeked.frames, full.frames - targetFrame)

        let fullSamples = full.monoFloats
        let seekSamples = seeked.monoFloats
        XCTAssertGreaterThanOrEqual(seekSamples.count, 8200)
        for index in 0..<8192 {
            XCTAssertEqual(
                seekSamples[index],
                fullSamples[targetFrame + index],
                accuracy: 1e-5,
                "sample \(index)"
            )
        }
    }

    /// The piped Ogg Opus fixture decodes through the streaming decoder.
    func testStreamDecoderDecodesPipedOpus() throws {
        let data = try Fixtures.data("piped-opus.ogg")
        let source = DataByteSource(data: data, isRandomAccess: false)
        let progress = DecoderProgress()
        let decoder = try StreamDecoder(source: source, skipSeconds: 0, progress: progress)
        let decoded = try decodeAll(decoder)
        XCTAssertEqual(decoder.format?.sampleRate, 48000)
        XCTAssertEqual(decoder.format?.channels, 1)
        XCTAssertEqual(decoded.frames, 144000)
        XCTAssertGreaterThan(decoded.peak, 0.05)
        XCTAssertGreaterThan(progress.bytesConsumed, Int64(data.count) - 1)
        XCTAssertEqual(progress.decodedFrames, 144000)
    }

    /// The streaming decoder skips the requested start seconds.
    func testStreamDecoderSkipsStartSeconds() throws {
        let data = try Fixtures.data("piped-opus.ogg")
        let fullSource = DataByteSource(data: data, isRandomAccess: false)
        let full = try decodeAll(
            try StreamDecoder(source: fullSource, skipSeconds: 0, progress: DecoderProgress())
        )
        XCTAssertEqual(full.frames, 144000)

        let source = DataByteSource(data: data, isRandomAccess: false)
        let seeked = try decodeAll(
            try StreamDecoder(source: source, skipSeconds: 1.5, progress: DecoderProgress())
        )
        XCTAssertEqual(seeked.frames, 144000 - 72000)
        let fullSamples = full.monoFloats
        let seekSamples = seeked.monoFloats
        XCTAssertGreaterThanOrEqual(seekSamples.count, 4096)
        for index in 0..<4096 {
            XCTAssertEqual(
                seekSamples[index],
                fullSamples[72000 + index],
                accuracy: 1e-5,
                "sample \(index)"
            )
        }
    }

    /// The streaming decoder keeps the whole Ogg stream across short reads.
    func testStreamDecoderHandlesShortReads() throws {
        let data = try Fixtures.data("piped-opus.ogg")
        for maxRead in [1000, 24000] {
            let source = DataByteSource(data: data, isRandomAccess: false, maxRead: maxRead)
            let decoder = try StreamDecoder(source: source, skipSeconds: 0, progress: DecoderProgress())
            let decoded = try decodeAll(decoder)
            XCTAssertEqual(decoded.frames, 144000, "maxRead \(maxRead)")
        }
    }

    /// Seeking an MP3 trims the encoder padding at the end.
    func testMP3SeekStopsAtTrimmedEnd() throws {
        let data = try Fixtures.data("tone-128k.mp3")
        let decoder = try RandomAccessDecoder(
            source: DataByteSource(data: data, isRandomAccess: true),
            startingAt: 1.5
        )
        let decoded = try decodeAll(decoder)
        XCTAssertEqual(decoded.frames, 66150)
    }

    /// MP3 gapless info is found after a large ID3v2 tag.
    func testMP3GaplessInfoSkipsLargeID3Tag() throws {
        let payloadSize = 9990
        var tagged = Data([0x49, 0x44, 0x33, 0x04, 0x00, 0x00])
        tagged.append(contentsOf: [
            UInt8((payloadSize >> 21) & 0x7F),
            UInt8((payloadSize >> 14) & 0x7F),
            UInt8((payloadSize >> 7) & 0x7F),
            UInt8(payloadSize & 0x7F),
        ])
        tagged.append(Data(count: payloadSize))
        tagged.append(try Fixtures.data("tone-128k.mp3"))
        let decoder = try RandomAccessDecoder(
            source: DataByteSource(data: tagged, isRandomAccess: true),
            startingAt: 0
        )
        let decoded = try decodeAll(decoder)
        XCTAssertEqual(decoded.frames, 132300)
    }

    /// The MP3 decoder trims the encoder delay, so its decoded audio matches the WAV at lag zero.
    func testMP3DecodedMatchesWavAtLagZero() throws {
        let wav = try decodeAll(try RandomAccessDecoder(
            source: DataByteSource(data: try Fixtures.data("tone.wav"), isRandomAccess: true),
            startingAt: 0
        )).monoFloats
        let mp3 = try decodeAll(try RandomAccessDecoder(
            source: DataByteSource(data: try Fixtures.data("tone-128k.mp3"), isRandomAccess: true),
            startingAt: 0
        )).monoFloats
        let start = 20_000
        let length = 8_000
        let range = 1_200
        guard mp3.count > start + length + range, wav.count > start + length + range else {
            XCTFail("the fixtures are too short")
            return
        }
        var bestLag = 0
        var bestError = Double.infinity
        for lag in -range...range {
            var error = 0.0
            for index in 0..<length {
                let difference = Double(mp3[start + index]) - Double(wav[start + index + lag])
                error += difference * difference
            }
            if error < bestError {
                bestError = error
                bestLag = lag
            }
        }
        XCTAssertEqual(bestLag, 0, "the smallest error is at lag \(bestLag)")
    }
}

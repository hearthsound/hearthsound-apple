// SPDX-License-Identifier: MPL-2.0
// QualityTextTests: the readable quality labels of stored files.
import Foundation
import HSModel
import HSScreens
import Testing

@Suite("QualityText")
struct QualityTextTests {
    /// A stored file with a quality block.
    private func file(
        suffix: String,
        bitrate: Int? = nil,
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        lossless: Bool? = nil
    ) -> StoredFile {
        let quality: Quality?
        if bitrate == nil, sampleRate == nil, bitDepth == nil, lossless == nil {
            quality = nil
        } else {
            quality = Quality(
                format: suffix.isEmpty ? nil : suffix,
                bitrateKbps: bitrate,
                sampleRate: sampleRate,
                bitDepth: bitDepth,
                lossless: lossless
            )
        }
        return StoredFile(contentType: "audio/flac", suffix: suffix, size: 1, duration: 3, quality: quality)
    }

    /// Checks a 16 bit, 44.1 kHz FLAC shows only its format.
    @Test func losslessBaseLabel() {
        let label = QualityText.label(file(suffix: "flac", bitrate: 900, sampleRate: 44_100, bitDepth: 16, lossless: true))
        #expect(label == "FLAC")
    }

    /// Checks high-resolution lossless files add their depth and rate.
    @Test func losslessHighResolutionLabel() {
        let label = QualityText.label(file(suffix: "flac", bitrate: 2300, sampleRate: 96_000, bitDepth: 24, lossless: true))
        #expect(label == "FLAC 24-bit/96 kHz")
    }

    /// Checks formatted name of a lossy file shows its bitrate.
    @Test func lossyBitrateLabel() {
        let label = QualityText.label(file(suffix: "mp3", bitrate: 320, sampleRate: 44_100, bitDepth: 16, lossless: false))
        #expect(label == "MP3 320")
    }

    /// Checks a file without a suffix has no label.
    @Test func noSuffixHasNoLabel() {
        #expect(QualityText.label(file(suffix: "")) == nil)
        #expect(QualityText.label(file(suffix: "   ")) == nil)
    }

    /// Checks lossless formats are read from the suffix when the quality block is absent.
    @Test func losslessFromSuffixWithoutQualityBlock() {
        #expect(QualityText.label(file(suffix: "flac")) == "FLAC")
        #expect(QualityText.label(file(suffix: "wav")) == "WAV")
    }

    /// Checks a 88.2 kHz file shows its rate with one decimal.
    @Test func highSampleRateAddsOnlyTheRate() {
        let label = QualityText.label(file(suffix: "flac", sampleRate: 88_200, bitDepth: 16, lossless: true))
        #expect(label == "FLAC 16-bit/88.2 kHz")
    }

    /// Checks a lossy file without a bitrate shows only its format.
    @Test func lossyWithoutBitrateShowsOnlyTheFormat() {
        let label = QualityText.label(file(suffix: "opus", lossless: false))
        #expect(label == "OPUS")
    }
}

// SPDX-License-Identifier: MPL-2.0
// QualityText: the readable quality label of a stored file.
import Foundation
import HSModel

/// Formats a stored file's quality for the player, as the web client does.
package enum QualityText {
    /// The suffixes that name a lossless container, used when the server reports no quality.
    private static let losslessSuffixes: Set<String> = ["flac", "wav", "aiff", "aif", "wv"]

    /// The quality label of a stored file, such as `FLAC`, `FLAC 24-bit/96 kHz` or `MP3 320`.
    ///
    /// The vendor quality block wins over the suffix when the server reports it.
    /// Lossless files add their bit depth and sample rate above 16 bit or 48 kHz;
    /// lossy files add their bitrate. A file without a suffix has no label.
    ///
    /// - Parameter file: The stored file.
    /// - Returns: The label, or nil when the file has no suffix.
    package static func label(_ file: StoredFile) -> String? {
        let suffix = file.suffix.trimmingCharacters(in: .whitespaces).lowercased()
        guard !suffix.isEmpty else { return nil }
        let name = suffix.uppercased()
        let quality = file.quality
        let lossless = quality?.lossless ?? losslessSuffixes.contains(suffix)
        if lossless {
            let bitDepth = quality?.bitDepth
            let sampleRate = quality?.sampleRate
            let hiRes = (bitDepth ?? 0) > 16 || (sampleRate ?? 0) > 48_000
            if !hiRes {
                return name
            }
            var parts: [String] = []
            if let bitDepth {
                parts.append("\(bitDepth)-bit")
            }
            if let sampleRate {
                parts.append("\(kilohertz(sampleRate)) kHz")
            }
            return parts.isEmpty ? name : "\(name) \(parts.joined(separator: "/"))"
        }
        if let bitrate = quality?.bitrateKbps, bitrate > 0 {
            return "\(name) \(bitrate)"
        }
        return name
    }

    /// Formats a sample rate in kilohertz with at most one decimal.
    ///
    /// - Parameter sampleRate: The sample rate in hertz.
    /// - Returns: The rate in kilohertz without a trailing `.0`.
    private static func kilohertz(_ sampleRate: Int) -> String {
        let value = Double(sampleRate) / 1000
        let rounded = (value * 10).rounded() / 10
        if rounded == rounded.rounded() {
            return String(Int(rounded))
        }
        return String(format: "%.1f", rounded)
    }
}

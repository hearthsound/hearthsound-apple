// SPDX-License-Identifier: MPL-2.0
// FormatPolicy: decides whether a stored file is played raw or transcoded.
import Foundation
import HSModel
import HSRestAPI

/// How the app plays a stored file.
package enum FormatPolicy {
    /// The content types the engine decodes from the stored file.
    private static let rawContentTypes: Set<String> = [
        "audio/mpeg",
        "audio/flac",
        "audio/wav",
        "audio/aiff",
        "audio/mp4",
        "audio/aac",
    ]

    /// The content type of a server transcode and of a growing stream.
    package static let transcodedContentType = "audio/ogg"

    /// The delivery for a stored file.
    ///
    /// - Parameters:
    ///   - contentType: The stored file's MIME type.
    ///   - suffix: The file's lowercase suffix, which separates Ogg Vorbis from Ogg Opus.
    /// - Returns: `.raw` for the engine's supported formats, `.transcode` otherwise.
    package static func delivery(contentType: String, suffix: String) -> Delivery {
        let base = contentType
            .lowercased()
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if base == "audio/ogg" {
            return suffix.lowercased() == "opus" ? .raw : .transcode
        }
        return rawContentTypes.contains(base) ? .raw : .transcode
    }

    /// Whether a transcode of a stored file must be mixed down to stereo.
    ///
    /// The engine cannot decode Opus streams with more than two channels.
    ///
    /// - Parameter channels: The channel count the server reports; 0 when it could not read it.
    /// - Returns: True for more than two channels and for an unreadable count.
    package static func limitsToStereo(channels: Int?) -> Bool {
        guard let channels else { return false }
        return channels == 0 || channels > 2
    }

    /// The file delivery chosen for a download.
    ///
    /// A format the engine cannot play raw is always transcoded. Otherwise the
    /// original quality downloads the stored file and the smaller quality
    /// transcodes files above 256 kbit/s.
    ///
    /// - Parameters:
    ///   - file: The server's stored file.
    ///   - quality: The download quality setting.
    /// - Returns: `.raw` for the stored file, `.transcode` for an Opus transcode.
    package static func downloadDelivery(for file: StoredFile, quality: DownloadQuality) -> Delivery {
        if delivery(contentType: file.contentType, suffix: file.suffix) == .transcode {
            return .transcode
        }
        switch quality {
        case .original:
            return .raw
        case .smaller:
            guard file.duration > 0, file.size > 0 else { return .raw }
            let kbps = Double(file.size) * 8 / file.duration / 1000
            return kbps <= 256 ? .raw : .transcode
        }
    }
}

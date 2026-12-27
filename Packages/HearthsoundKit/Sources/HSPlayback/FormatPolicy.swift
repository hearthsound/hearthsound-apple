// SPDX-License-Identifier: MPL-2.0
// FormatPolicy: decides whether a stored file is played raw or transcoded.
import Foundation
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
        "audio/ogg",
    ]

    /// The content type of a server transcode and of a growing stream.
    package static let transcodedContentType = "audio/ogg"

    /// The delivery for a stored file.
    ///
    /// - Parameter contentType: The stored file's MIME type.
    /// - Returns: `.raw` for the engine's supported formats, `.transcode` otherwise.
    package static func delivery(contentType: String) -> Delivery {
        let base = contentType
            .lowercased()
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return rawContentTypes.contains(base) ? .raw : .transcode
    }
}

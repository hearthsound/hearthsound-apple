// SPDX-License-Identifier: MPL-2.0
// Downloads: the types shared by the store, the transport and the download manager.
import Foundation

/// One place a song is wanted for download or offline playing.
package enum DownloadSource: Hashable, Sendable {
    /// One album's tracks.
    case album(String)
    /// One playlist's songs.
    case playlist(String)
    /// The caller's liked songs.
    case liked
    /// Songs added one at a time.
    case songs

    /// The source's stable key, as stored in the database.
    package var key: String {
        switch self {
        case .album(let id): return "album:\(id)"
        case .playlist(let id): return "playlist:\(id)"
        case .liked: return "liked"
        case .songs: return "downloaded-songs"
        }
    }

    /// Parses a stored source key.
    ///
    /// - Parameter key: The key from the database.
    package init?(key: String) {
        if key == "liked" {
            self = .liked
        } else if key == "downloaded-songs" {
            self = .songs
        } else if key.hasPrefix("album:") {
            self = .album(String(key.dropFirst("album:".count)))
        } else if key.hasPrefix("playlist:") {
            self = .playlist(String(key.dropFirst("playlist:".count)))
        } else {
            return nil
        }
    }

    /// The stored library collection whose songs this source holds, when there is one.
    package var collection: SongCollection? {
        switch self {
        case .album(let id): return .album(id)
        case .playlist(let id): return .playlist(id)
        case .liked: return .liked
        case .songs: return nil
        }
    }
}

/// How large a downloaded file should be.
package enum DownloadQuality: String, Codable, Hashable, Sendable, CaseIterable {
    /// The server's stored file.
    case original
    /// Opus at 256 kbit/s, or the stored file when it is no larger.
    case smaller
}

/// The file name of a download.
///
/// - Parameters:
///   - songID: The song's client id.
///   - file: The server's stored file.
///   - isTranscode: Whether the download is an Opus transcode.
/// - Returns: `<songID>-<size>.<suffix>`, or `<songID>-<size>.t.opus` for a transcode; nil when the song id cannot be a file name.
package func downloadFileName(songID: String, file: StoredFile, isTranscode: Bool) -> String? {
    guard !songID.isEmpty, !songID.contains("/"), !file.suffix.contains("/") else { return nil }
    if isTranscode {
        return "\(songID)-\(file.size).t.opus"
    }
    return "\(songID)-\(file.size).\(file.suffix)"
}

/// Why a song could not be downloaded.
package enum DownloadFailure: Equatable, Hashable, Sendable {
    /// The server has no stored file for the song.
    case notOnServer
    /// The downloaded file was not the size or format expected.
    case damaged
    /// The server refused or failed the transfer.
    case serverError
    /// The server could not fetch the song.
    case fetchFailed(String)

    /// The text stored in the database.
    package var stored: String {
        switch self {
        case .notOnServer: return "notOnServer"
        case .damaged: return "damaged"
        case .serverError: return "serverError"
        case .fetchFailed(let reason): return "fetchFailed:\(reason)"
        }
    }

    /// Parses the stored text.
    ///
    /// - Parameter raw: The text from the database.
    package init?(stored raw: String) {
        if raw == "notOnServer" {
            self = .notOnServer
        } else if raw == "damaged" {
            self = .damaged
        } else if raw == "serverError" {
            self = .serverError
        } else if raw.hasPrefix("fetchFailed:") {
            self = .fetchFailed(String(raw.dropFirst("fetchFailed:".count)))
        } else {
            return nil
        }
    }
}

/// Why a wanted song is not being downloaded yet.
package enum DownloadWait: Equatable, Hashable, Sendable {
    /// The network is expensive and cellular downloads are off.
    case wifi
    /// The device has no connection.
    case connection
    /// The server is not reachable.
    case server
    /// The download limit would be passed.
    case limit
    /// The phone is short of space.
    case space
    /// The server's daily fetch quota is used up.
    case quota
}

/// A download started or waiting to be started.
package struct DownloadAttempt: Equatable, Sendable {
    /// The song's client id.
    package let songID: String
    /// The file name in the downloads folder.
    package let fileName: String
    /// The stored file the download was built from.
    package let file: StoredFile
    /// Whether the downloaded file is a transcode.
    package let isTranscode: Bool
    /// How many transfers failed in a retryable way.
    package let attempts: Int
    /// Why the last try failed, when it did.
    package let failure: DownloadFailure?

    /// Creates a download attempt.
    package init(
        songID: String,
        fileName: String,
        file: StoredFile,
        isTranscode: Bool,
        attempts: Int = 0,
        failure: DownloadFailure? = nil
    ) {
        self.songID = songID
        self.fileName = fileName
        self.file = file
        self.isTranscode = isTranscode
        self.attempts = attempts
        self.failure = failure
    }
}

/// The network the phone is on, in the form the app needs.
public struct NetworkPath: Sendable, Equatable {
    /// Whether a connection is available at all.
    public let isSatisfied: Bool
    /// Whether the connection is cellular or a personal hotspot.
    public let isExpensive: Bool

    /// Creates a network path.
    ///
    /// - Parameters:
    ///   - isSatisfied: Whether a connection is available.
    ///   - isExpensive: Whether the connection is cellular or a hotspot.
    public init(isSatisfied: Bool, isExpensive: Bool) {
        self.isSatisfied = isSatisfied
        self.isExpensive = isExpensive
    }
}

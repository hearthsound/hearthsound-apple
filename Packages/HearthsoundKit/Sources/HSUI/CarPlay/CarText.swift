// SPDX-License-Identifier: MPL-2.0
// CarText: localized text for CarPlay row and screen strings.
#if os(iOS)
import Foundation
import HSCarModel
import HSScreens

extension CarText {
    /// The localized text shown for this value.
    var text: String {
        switch self {
        case .literal(let value):
            return value
        case .home:
            return String(localized: "Home", bundle: #bundle)
        case .library:
            return String(localized: "Library", bundle: #bundle)
        case .playlists:
            return String(localized: "Playlists", bundle: #bundle)
        case .artists:
            return String(localized: "Artists", bundle: #bundle)
        case .albums:
            return String(localized: "Albums", bundle: #bundle)
        case .likedSongs:
            return String(localized: "Liked Songs", bundle: #bundle)
        case .songs:
            return String(localized: "Songs", bundle: #bundle)
        case .downloaded:
            return String(localized: "Downloaded", bundle: #bundle)
        case .noDownloads:
            return String(localized: "No Downloads", bundle: #bundle)
        case .allSongs:
            return String(localized: "All Songs", bundle: #bundle)
        case .shuffle:
            return String(localized: "Shuffle", bundle: #bundle)
        case .upNext:
            return String(localized: "Up Next", bundle: #bundle)
        case .nothingPlayedYet:
            return String(localized: "Nothing Played Yet", bundle: #bundle)
        case .noPlaylists:
            return String(localized: "No Playlists", bundle: #bundle)
        case .noArtists:
            return String(localized: "No Artists", bundle: #bundle)
        case .noAlbums:
            return String(localized: "No Albums", bundle: #bundle)
        case .noSongs:
            return String(localized: "No Songs", bundle: #bundle)
        case .notSignedIn:
            return String(localized: "Not Signed In", bundle: #bundle)
        case .couldNotReadSavedAccount:
            return String(localized: "Could not read the saved account.", bundle: #bundle)
        case .updateRequired:
            return String(localized: "Update Required", bundle: #bundle)
        case .offline:
            return String(localized: "Offline", bundle: #bundle)
        case .serverNotReachable:
            return String(localized: "Server Not Reachable", bundle: #bundle)
        case .songCount(let count):
            return String(localized: "\(count) songs", bundle: #bundle)
        case .letterRange(let first, let last):
            return first == last ? first : "\(first) - \(last)"
        case .status(let message):
            return message.text
        }
    }
}
#endif

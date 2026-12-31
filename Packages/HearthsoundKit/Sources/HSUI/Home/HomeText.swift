// SPDX-License-Identifier: MPL-2.0
// HomeText: the section titles and symbols of the Home screen.
import Foundation
import HSModel

/// The localized titles of the Home sections.
enum HomeText {
    /// The title of one Home section.
    ///
    /// - Parameters:
    ///   - section: The section.
    ///   - seedName: The seed artist of Because You Listen, when known.
    /// - Returns: The localized title.
    static func title(_ section: HomeSection, seedName: String? = nil) -> String {
        switch section {
        case .recentlyPlayed:
            return String(localized: "Recently Played", bundle: #bundle)
        case .recommendedAlbums:
            return String(localized: "Recommended Albums", bundle: #bundle)
        case .recommendedStations:
            return String(localized: "Recommended Stations", bundle: #bundle)
        case .recentlyAdded:
            return String(localized: "Recently Added", bundle: #bundle)
        case .becauseYouListen:
            if let seedName, !seedName.isEmpty {
                return String(
                    format: String(localized: "Because You Listen to %@", bundle: #bundle),
                    seedName
                )
            }
            return String(localized: "Because You Listen to an Artist", bundle: #bundle)
        case .likedAlbums:
            return String(localized: "Liked Albums", bundle: #bundle)
        case .generatedPlaylists:
            return String(localized: "Generated Playlists", bundle: #bundle)
        case .likedArtists:
            return String(localized: "Liked Artists", bundle: #bundle)
        case .mostPlayed:
            return String(localized: "Most Played", bundle: #bundle)
        case .highestRated:
            return String(localized: "Highest Rated", bundle: #bundle)
        case .randomAlbums:
            return String(localized: "Random Albums", bundle: #bundle)
        case .likedSongs:
            return String(localized: "Liked Songs", bundle: #bundle)
        case .randomSongs:
            return String(localized: "Random Songs", bundle: #bundle)
        }
    }

    /// The SF Symbol of a section's kind, for empty and placeholder views.
    ///
    /// - Parameter section: The section.
    /// - Returns: The symbol name.
    static func symbol(_ section: HomeSection) -> String {
        switch section.kind {
        case .album, .recent:
            return "square.stack"
        case .artist:
            return "music.mic"
        case .playlist:
            return "music.note.list"
        case .station:
            return "dot.radiowaves.left.and.right"
        case .song:
            return "music.note"
        }
    }

    /// The route a shelf title opens for its full list.
    ///
    /// - Parameter section: The section.
    /// - Returns: The route.
    static func route(_ section: HomeSection) -> Route {
        switch section {
        case .likedAlbums:
            return .likedAlbums
        case .likedArtists:
            return .likedArtists
        default:
            return .homeList(section)
        }
    }
}

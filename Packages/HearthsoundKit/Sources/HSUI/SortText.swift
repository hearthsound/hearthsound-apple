// SPDX-License-Identifier: MPL-2.0
// SortText: localized labels for the song, album and artist orders and filters.
import Foundation
import HSModel

/// The localized menu labels of the song, album and artist orders.
enum SortText {
    /// The label of a song order.
    ///
    /// - Parameter sort: The order.
    /// - Returns: The localized label.
    static func song(_ sort: SongSort) -> String {
        switch sort {
        case .title:
            return String(localized: "A-Z", bundle: #bundle)
        case .artist:
            return String(localized: "Artist A-Z", bundle: #bundle)
        case .album:
            return String(localized: "Album A-Z", bundle: #bundle)
        case .added:
            return String(localized: "Recently Added", bundle: #bundle)
        case .played:
            return String(localized: "Recently Played", bundle: #bundle)
        case .year:
            return String(localized: "Year", bundle: #bundle)
        }
    }

    /// The label of an album order.
    ///
    /// - Parameter sort: The order.
    /// - Returns: The localized label.
    static func album(_ sort: AlbumSort) -> String {
        switch sort {
        case .name:
            return String(localized: "A-Z", bundle: #bundle)
        case .artist:
            return String(localized: "Artist A-Z", bundle: #bundle)
        case .newest:
            return String(localized: "Recently Added", bundle: #bundle)
        case .recent:
            return String(localized: "Recently Played", bundle: #bundle)
        case .frequent:
            return String(localized: "Most Played", bundle: #bundle)
        case .highest:
            return String(localized: "Rating", bundle: #bundle)
        case .starred:
            return String(localized: "Liked", bundle: #bundle)
        case .year:
            return String(localized: "Year", bundle: #bundle)
        case .random:
            return String(localized: "Random", bundle: #bundle)
        }
    }

    /// The label of an artist order.
    ///
    /// - Parameter sort: The order.
    /// - Returns: The localized label.
    static func artist(_ sort: ArtistSort) -> String {
        switch sort {
        case .name:
            return String(localized: "A-Z", bundle: #bundle)
        case .added:
            return String(localized: "Recently Added", bundle: #bundle)
        case .played:
            return String(localized: "Most Played", bundle: #bundle)
        }
    }
}

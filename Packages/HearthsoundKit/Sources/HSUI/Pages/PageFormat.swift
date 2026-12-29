// SPDX-License-Identifier: MPL-2.0
// PageFormat: release details, album type labels, artist links and card subtitles.
import Foundation
import HSModel

/// The wording rules of the album and artist pages.
enum PageFormat {
    /// One link with its visible label.
    struct LabeledLink: Hashable {
        /// The visible label.
        let label: String
        /// The page's URL.
        let url: String
    }

    /// The album page's detail line: the date, the type and the edition joined
    /// with " - ".
    ///
    /// - Parameter detail: The album page detail.
    /// - Returns: The detail line, or an empty string when nothing is known.
    static func releaseDetails(_ detail: AlbumDetail) -> String {
        var parts: [String] = []
        if let date = releaseDateLabel(detail.releaseDate, year: detail.year) {
            parts.append(date)
        }
        if let type = albumTypeLabel(detail.albumType) {
            parts.append(type)
        }
        if let edition = detail.edition, !edition.isEmpty {
            parts.append(edition)
        }
        return parts.joined(separator: " - ")
    }

    /// The date an album page states: a full date in long form, otherwise the
    /// year.
    ///
    /// - Parameters:
    ///   - releaseDate: The stored release date, `YYYY`, `YYYY-MM` or `YYYY-MM-DD`.
    ///   - year: The stored year.
    /// - Returns: The date label, or nil when neither is known.
    static func releaseDateLabel(_ releaseDate: String?, year: Int?) -> String? {
        if let releaseDate, releaseDate.count == 10 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"
            if let date = formatter.date(from: releaseDate) {
                var style = Date.FormatStyle(date: .long, time: .omitted)
                style.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
                return date.formatted(style)
            }
        }
        if let year, year > 0 {
            return String(year)
        }
        if let releaseDate, releaseDate.count >= 4 {
            let prefix = String(releaseDate.prefix(4))
            if prefix.allSatisfy(\.isNumber) {
                return prefix
            }
        }
        return nil
    }

    /// The label of a release type the page names.
    ///
    /// - Parameter albumType: The stored release type.
    /// - Returns: The label, or nil for a type the page does not name.
    static func albumTypeLabel(_ albumType: String?) -> String? {
        switch albumType {
        case "album":
            return String(localized: "Album", bundle: #bundle)
        case "ep":
            return String(localized: "EP", bundle: #bundle)
        case "single":
            return String(localized: "Single", bundle: #bundle)
        case "compilation":
            return String(localized: "Compilation", bundle: #bundle)
        case "live":
            return String(localized: "Live", bundle: #bundle)
        case "remix":
            return String(localized: "Remix", bundle: #bundle)
        case "soundtrack":
            return String(localized: "Soundtrack", bundle: #bundle)
        default:
            return nil
        }
    }

    /// The external links the artist page shows, in server order.
    ///
    /// A kind without a label and a link without a URL are left out.
    ///
    /// - Parameter links: The stored links.
    /// - Returns: The links with their labels.
    static func artistLinks(_ links: [ArtistLink]) -> [LabeledLink] {
        links.compactMap { link in
            guard let label = linkLabel(link.kind), !link.url.isEmpty else { return nil }
            return LabeledLink(label: label, url: link.url)
        }
    }

    /// The label of one link kind.
    ///
    /// - Parameter kind: The stored link kind.
    /// - Returns: The label, or nil for a kind the page does not name.
    static func linkLabel(_ kind: String) -> String? {
        switch kind {
        case "homepage":
            return String(localized: "Website", bundle: #bundle)
        case "wikipedia":
            return String(localized: "Wikipedia", bundle: #bundle)
        case "wikidata":
            return String(localized: "Wikidata", bundle: #bundle)
        case "lastfm":
            return String(localized: "Last.fm", bundle: #bundle)
        case "discogs":
            return String(localized: "Discogs", bundle: #bundle)
        case "allmusic":
            return String(localized: "AllMusic", bundle: #bundle)
        case "bandcamp":
            return String(localized: "Bandcamp", bundle: #bundle)
        case "musicbrainz":
            return String(localized: "MusicBrainz", bundle: #bundle)
        default:
            return nil
        }
    }

    /// The line under an album card on the artist page: the year, then EP or
    /// Single when one applies.
    ///
    /// - Parameter album: The album the card draws.
    /// - Returns: The subtitle, or an empty string when neither is known.
    static func artistAlbumSubtitle(_ album: Album) -> String {
        var parts: [String] = []
        if let year = album.year, year > 0 {
            parts.append(String(year))
        }
        if album.albumType == "ep" {
            parts.append(String(localized: "EP", bundle: #bundle))
        } else if album.albumType == "single" {
            parts.append(String(localized: "Single", bundle: #bundle))
        }
        return parts.joined(separator: " - ")
    }

    /// The artist's albums in discography order: newest year first, then by
    /// title.
    ///
    /// - Parameter albums: The albums the page lists.
    /// - Returns: The albums sorted for the Albums section.
    static func discography(_ albums: [Album]) -> [Album] {
        albums.sorted { first, second in
            let firstYear = first.year ?? 0
            let secondYear = second.year ?? 0
            if firstYear != secondYear {
                return firstYear > secondYear
            }
            return first.title.localizedStandardCompare(second.title) == .orderedAscending
        }
    }
}

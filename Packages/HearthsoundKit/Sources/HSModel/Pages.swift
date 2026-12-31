// SPDX-License-Identifier: MPL-2.0
// Pages: album and artist page details, Home shelf items and the Home layout.
import Foundation

/// What the app knows about one album or artist outside its own page: the
/// caller's opinion and whether the library holds it.
package struct EntityStatus: Hashable, Sendable {
    /// The caller's opinion of the entity.
    package var feedback: Feedback
    /// Whether the library holds the entity, or nil when the server has not said.
    package var inLibrary: Bool?

    /// Creates an entity status.
    ///
    /// - Parameters:
    ///   - feedback: The caller's opinion of the entity.
    ///   - inLibrary: Whether the library holds the entity, or nil when unknown.
    package init(feedback: Feedback = Feedback(), inLibrary: Bool? = nil) {
        self.feedback = feedback
        self.inLibrary = inLibrary
    }
}

/// One album's page: release details, credits, opinion and the more-by-artist shelf.
public struct AlbumDetail: Codable, Hashable, Sendable, Identifiable {
    /// The album's client id (`al_...`).
    public let id: String
    /// The album's title.
    public let title: String
    /// The edition label, when the release states one.
    public let edition: String?
    /// The display artist line.
    public let artistLine: String
    /// The credited artists, in order.
    public let artists: [ArtistCredit]
    /// The release date as stored: `YYYY`, `YYYY-MM` or `YYYY-MM-DD`.
    public let releaseDate: String?
    /// The release year, when known.
    public let year: Int?
    /// The release type, such as `album`, `ep` or `single`.
    public let albumType: String?
    /// How many songs the album holds.
    public let trackCount: Int?
    /// How long the album plays in seconds, when known.
    public let duration: TimeInterval?
    /// Whether the caller's personal library holds the album.
    public let inLibrary: Bool
    /// The caller's opinion of the album.
    public let feedback: Feedback
    /// Albums by the same artist, for the more-by-artist shelf.
    public let moreByArtist: [Album]
    /// Whether the stored data covers the page; a false value is read again.
    public let isComplete: Bool

    /// Creates an album page detail.
    ///
    /// - Parameters:
    ///   - id: The album's client id.
    ///   - title: The album's title.
    ///   - edition: The edition label, when any.
    ///   - artistLine: The display artist line.
    ///   - artists: The credited artists, in order.
    ///   - releaseDate: The stored release date.
    ///   - year: The release year, when known.
    ///   - albumType: The release type.
    ///   - trackCount: How many songs the album holds.
    ///   - duration: How long the album plays in seconds.
    ///   - inLibrary: Whether the library holds the album.
    ///   - feedback: The caller's opinion of the album.
    ///   - moreByArtist: Albums by the same artist.
    ///   - isComplete: Whether the stored data covers the page.
    public init(
        id: String,
        title: String,
        edition: String? = nil,
        artistLine: String = "",
        artists: [ArtistCredit] = [],
        releaseDate: String? = nil,
        year: Int? = nil,
        albumType: String? = nil,
        trackCount: Int? = nil,
        duration: TimeInterval? = nil,
        inLibrary: Bool = true,
        feedback: Feedback = Feedback(),
        moreByArtist: [Album] = [],
        isComplete: Bool = true
    ) {
        self.id = id
        self.title = title
        self.edition = edition
        self.artistLine = artistLine
        self.artists = artists
        self.releaseDate = releaseDate
        self.year = year
        self.albumType = albumType
        self.trackCount = trackCount
        self.duration = duration
        self.inLibrary = inLibrary
        self.feedback = feedback
        self.moreByArtist = moreByArtist
        self.isComplete = isComplete
    }

    /// Returns a copy with an optimistic feedback or library change.
    ///
    /// - Parameter change: The change to apply.
    /// - Returns: The detail with the fields the change names replaced.
    package func applying(_ change: EntityChange) -> AlbumDetail {
        AlbumDetail(
            id: id,
            title: title,
            edition: edition,
            artistLine: artistLine,
            artists: artists,
            releaseDate: releaseDate,
            year: year,
            albumType: albumType,
            trackCount: trackCount,
            duration: duration,
            inLibrary: change.inLibrary ?? inLibrary,
            feedback: change.feedback ?? feedback,
            moreByArtist: moreByArtist,
            isComplete: isComplete
        )
    }
}

/// One external page of an artist.
public struct ArtistLink: Codable, Hashable, Sendable {
    /// The kind of page, such as `wikipedia` or `homepage`.
    public let kind: String
    /// The page's URL.
    public let url: String

    /// Creates an artist link.
    ///
    /// - Parameters:
    ///   - kind: The kind of page.
    ///   - url: The page's URL.
    public init(kind: String, url: String) {
        self.kind = kind
        self.url = url
    }
}

/// One artist's page: biography, links, opinion, discography and similar artists.
public struct ArtistDetail: Codable, Hashable, Sendable, Identifiable {
    /// The artist's client id (`ar_...`).
    public let id: String
    /// The artist's display name.
    public let name: String
    /// The biography a provider stated, when one is stored.
    public let biography: String?
    /// The external pages the artist links to.
    public let links: [ArtistLink]
    /// Whether the caller's personal library holds the artist.
    public let inLibrary: Bool
    /// The caller's opinion of the artist.
    public let feedback: Feedback
    /// The discography, newest first.
    public let albums: [Album]
    /// Artists the server considers similar.
    public let similarArtists: [Artist]
    /// Whether the stored data covers the page; a false value is read again.
    public let isComplete: Bool

    /// Creates an artist page detail.
    ///
    /// - Parameters:
    ///   - id: The artist's client id.
    ///   - name: The artist's display name.
    ///   - biography: The stored biography, when any.
    ///   - links: The external pages.
    ///   - inLibrary: Whether the library holds the artist.
    ///   - feedback: The caller's opinion of the artist.
    ///   - albums: The discography, newest first.
    ///   - similarArtists: Similar artists.
    ///   - isComplete: Whether the stored data covers the page.
    public init(
        id: String,
        name: String,
        biography: String? = nil,
        links: [ArtistLink] = [],
        inLibrary: Bool = true,
        feedback: Feedback = Feedback(),
        albums: [Album] = [],
        similarArtists: [Artist] = [],
        isComplete: Bool = true
    ) {
        self.id = id
        self.name = name
        self.biography = biography
        self.links = links
        self.inLibrary = inLibrary
        self.feedback = feedback
        self.albums = albums
        self.similarArtists = similarArtists
        self.isComplete = isComplete
    }

    /// Returns a copy with an optimistic feedback or library change.
    ///
    /// - Parameter change: The change to apply.
    /// - Returns: The detail with the fields the change names replaced.
    package func applying(_ change: EntityChange) -> ArtistDetail {
        ArtistDetail(
            id: id,
            name: name,
            biography: biography,
            links: links,
            inLibrary: change.inLibrary ?? inLibrary,
            feedback: change.feedback ?? feedback,
            albums: albums,
            similarArtists: similarArtists,
            isComplete: isComplete
        )
    }
}

/// One card on a Home shelf.
public enum ShelfItem: Codable, Hashable, Sendable, Identifiable {
    /// An album card.
    case album(Album)
    /// An artist card.
    case artist(Artist)
    /// A playlist card.
    case playlist(Playlist)
    /// A station card.
    case station(Station)

    /// A stable id across kinds.
    public var id: String {
        switch self {
        case .album(let album): return "album:\(album.id)"
        case .artist(let artist): return "artist:\(artist.id)"
        case .playlist(let playlist): return "playlist:\(playlist.id)"
        case .station(let station): return "station:\(station.seed.key)"
        }
    }

    /// The entity's client id without its kind.
    public var entityID: String {
        switch self {
        case .album(let album): return album.id
        case .artist(let artist): return artist.id
        case .playlist(let playlist): return playlist.id
        case .station(let station): return station.seed.key
        }
    }
}

/// What one Home shelf holds.
public struct HomeShelf: Codable, Hashable, Sendable {
    /// The cards, in shelf order.
    public let items: [ShelfItem]
    /// The artist the Because You Listen to shelf is seeded from, when known.
    public let seedName: String?

    /// Creates a Home shelf.
    ///
    /// - Parameters:
    ///   - items: The cards, in shelf order.
    ///   - seedName: The seed artist's name, when one is known.
    public init(items: [ShelfItem] = [], seedName: String? = nil) {
        self.items = items
        self.seedName = seedName
    }
}

/// The sections Home can show, in the web client's default order.
///
/// Mood Playlists are left out: the server has no data source for them.
public enum HomeSection: String, Codable, Hashable, Sendable, CaseIterable {
    /// Recently played albums, artists and playlists.
    case recentlyPlayed = "recently-played"
    /// Albums recommended by a listening service.
    case recommendedAlbums = "recommended-albums"
    /// Stations recommended by the server.
    case recommendedStations = "recommended-stations"
    /// Albums added to the library in the last week.
    case recentlyAdded = "recently-added"
    /// Albums similar to an artist the caller listens to.
    case becauseYouListen = "because-you-listen"
    /// The caller's liked albums.
    case likedAlbums = "liked-albums"
    /// Playlists generated by a listening service.
    case generatedPlaylists = "generated-playlists"
    /// The caller's liked artists.
    case likedArtists = "liked-artists"
    /// The most played albums.
    case mostPlayed = "most-played"
    /// The highest rated albums.
    case highestRated = "highest-rated"
    /// A random draw of albums.
    case randomAlbums = "random-albums"
    /// The caller's liked songs.
    case likedSongs = "liked-songs"
    /// A random draw of songs.
    case randomSongs = "random-songs"

    /// The shape of the cards the section shows.
    public enum Kind: String, Codable, Hashable, Sendable {
        /// Album cards.
        case album
        /// Artist cards.
        case artist
        /// Playlist cards.
        case playlist
        /// Song rows.
        case song
        /// Recently played cards.
        case recent
        /// Station cards.
        case station
    }

    /// Whether the section is shown when nothing was stored.
    public var defaultOn: Bool {
        switch self {
        case .mostPlayed, .highestRated, .randomAlbums, .likedSongs, .randomSongs:
            return false
        case .recentlyPlayed, .recommendedAlbums, .recommendedStations, .recentlyAdded,
             .becauseYouListen, .likedAlbums, .generatedPlaylists, .likedArtists:
            return true
        }
    }

    /// Whether the section draws what listening services answer.
    public var isDiscovery: Bool {
        self == .recommendedAlbums || self == .recommendedStations
            || self == .becauseYouListen || self == .generatedPlaylists
    }

    /// The shape of the cards the section shows.
    public var kind: Kind {
        switch self {
        case .recentlyPlayed:
            return .recent
        case .recommendedAlbums, .recentlyAdded, .becauseYouListen, .likedAlbums,
             .mostPlayed, .highestRated, .randomAlbums:
            return .album
        case .generatedPlaylists:
            return .playlist
        case .recommendedStations:
            return .station
        case .likedArtists:
            return .artist
        case .likedSongs, .randomSongs:
            return .song
        }
    }

    /// The ids hidden when nothing was stored.
    public static var defaultHidden: [String] {
        allCases.filter { !$0.defaultOn }.map(\.rawValue)
    }
}

/// The Home layout this device keeps: the section order and the hidden sections.
///
/// The stored shape is `{"v":1,"order":[...],"hidden":[...]}`. Unknown and
/// repeated ids are ignored, missing sections are appended in the default
/// order, and the default hidden set applies only when `hidden` is absent, so
/// a stored layout never hides a section a later build added.
public struct HomeLayout: Codable, Equatable, Sendable {
    /// The storage version.
    public var v: Int
    /// Every known section's raw value, in drawing order.
    public var order: [String]
    /// The raw values of the hidden sections.
    public var hidden: [String]

    /// The layout of a device with nothing stored.
    public static let standard = HomeLayout()

    /// Creates a layout, keeping only known ids and appending missing sections.
    ///
    /// - Parameters:
    ///   - order: The section order; unknown and repeated ids are dropped.
    ///   - hidden: The hidden sections; unknown ids are dropped.
    ///   - v: The storage version.
    public init(
        order: [String] = HomeSection.allCases.map(\.rawValue),
        hidden: [String] = HomeSection.defaultHidden,
        v: Int = 1
    ) {
        self.v = v
        self.order = Self.normalized(order)
        self.hidden = Self.knownIds(hidden)
    }

    /// Decodes a stored layout, applying the defaults to unknown or missing ids.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let order = (try? container.decodeIfPresent([String].self, forKey: .order)) ?? []
        let hidden: [String]
        if let stored = try? container.decodeIfPresent([String].self, forKey: .hidden) {
            hidden = stored
        } else {
            hidden = HomeSection.defaultHidden
        }
        self.init(order: order, hidden: hidden)
    }

    /// The sections in drawing order.
    public var sections: [HomeSection] {
        order.compactMap(HomeSection.init(rawValue:))
    }

    /// The sections that are not hidden, in drawing order.
    public var shownSections: [HomeSection] {
        sections.filter { !hidden.contains($0.rawValue) }
    }

    /// Shows or hides one section.
    ///
    /// - Parameters:
    ///   - section: The section to change.
    ///   - shown: Whether it is shown.
    public mutating func setShown(_ section: HomeSection, _ shown: Bool) {
        let id = section.rawValue
        hidden.removeAll { $0 == id }
        if !shown {
            hidden.append(id)
        }
    }

    /// Moves sections to a new position, as a drag reorder reports it.
    ///
    /// - Parameters:
    ///   - source: The offsets being moved.
    ///   - destination: The insertion offset before the move.
    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().compactMap { index in
            order.indices.contains(index) ? order[index] : nil
        }
        let removedBefore = source.filter { $0 < destination }.count
        var remaining = order.enumerated()
            .filter { !source.contains($0.offset) }
            .map(\.element)
        let insertion = min(max(destination - removedBefore, 0), remaining.count)
        remaining.insert(contentsOf: moving, at: insertion)
        order = Self.normalized(remaining)
    }

    /// Keeps the known ids, in order and without repeats, then appends the
    /// missing sections in the default order.
    private static func normalized(_ ids: [String]) -> [String] {
        var result = knownIds(ids)
        for section in HomeSection.allCases where !result.contains(section.rawValue) {
            result.append(section.rawValue)
        }
        return result
    }

    /// Keeps the known ids, in order and without repeats.
    private static func knownIds(_ ids: [String]) -> [String] {
        var result: [String] = []
        for id in ids where HomeSection(rawValue: id) != nil && !result.contains(id) {
            result.append(id)
        }
        return result
    }
}

// SPDX-License-Identifier: MPL-2.0
// Library: playlists, albums, artists, recent items and the player's queue choices.
import Foundation

/// A playlist as the library lists it.
public struct Playlist: Codable, Hashable, Sendable, Identifiable {
    /// The playlist's client id (`pl_...`).
    public let id: String
    /// The playlist's name.
    public let name: String
    /// How many songs the playlist holds.
    public let songCount: Int
    /// The total playing time in seconds.
    public let duration: TimeInterval
    /// The server's change timestamp as it sent it.
    public let changed: String
    /// Up to eight cover client ids: album ids, or track ids for tracks without
    /// an album.
    public let covers: [String]
    /// The listening service that generated the playlist, when one did.
    public let generatedBy: String?
    /// When a generated playlist is refreshed, when the server states one.
    public let expiresAt: Date?
    /// The owner's username; empty when unknown.
    public let owner: String
    /// Whether the playlist is shared with everyone on the server.
    public let isPublic: Bool
    /// Whether a generated playlist expires at its next refresh.
    public let isTemporary: Bool

    /// The longest playlist name the server accepts, in UTF-8 bytes.
    public static let maximumNameBytes = 255

    /// Whether a playlist name can be saved: not empty after trimming, and at
    /// most `maximumNameBytes` UTF-8 bytes.
    ///
    /// - Parameter name: The typed name.
    /// - Returns: True when the server accepts the name.
    public static func isValidName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.utf8.count <= maximumNameBytes
    }

    /// Creates a playlist.
    ///
    /// - Parameters:
    ///   - id: The playlist's client id.
    ///   - name: The playlist's name.
    ///   - songCount: How many songs the playlist holds.
    ///   - duration: The total playing time in seconds.
    ///   - changed: The server's change timestamp.
    ///   - covers: Up to eight cover client ids.
    ///   - generatedBy: The service that generated the playlist, when any.
    ///   - expiresAt: When the generated playlist is refreshed, when known.
    ///   - owner: The owner's username; empty when unknown.
    ///   - isPublic: Whether the playlist is shared on the server.
    ///   - isTemporary: Whether a generated playlist expires.
    public init(
        id: String,
        name: String,
        songCount: Int = 0,
        duration: TimeInterval = 0,
        changed: String = "",
        covers: [String] = [],
        generatedBy: String? = nil,
        expiresAt: Date? = nil,
        owner: String = "",
        isPublic: Bool = false,
        isTemporary: Bool = false
    ) {
        self.id = id
        self.name = name
        self.songCount = songCount
        self.duration = duration
        self.changed = changed
        self.covers = covers
        self.generatedBy = generatedBy
        self.expiresAt = expiresAt
        self.owner = owner
        self.isPublic = isPublic
        self.isTemporary = isTemporary
    }
}

/// An album as the library lists it.
public struct Album: Codable, Hashable, Sendable, Identifiable {
    /// The album's client id (`al_...`).
    public let id: String
    /// The album's title.
    public let title: String
    /// The display artist line.
    public let artistLine: String
    /// The edition label, when the release states one.
    public let edition: String?
    /// The release year, when known.
    public let year: Int?
    /// The title the album sorts under, when the server reports one.
    public let sortName: String?
    /// The credited artists' client ids, in order.
    public let artistIDs: [String]
    /// Whether the caller's personal library holds the album.
    public let inLibrary: Bool
    /// The release type the server stored, such as `album`, `ep` or `single`.
    public let albumType: String?

    /// Creates an album.
    ///
    /// - Parameters:
    ///   - id: The album's client id.
    ///   - title: The album's title.
    ///   - artistLine: The display artist line.
    ///   - edition: The edition label, when any.
    ///   - year: The release year, when known.
    ///   - sortName: The sort title, when known.
    ///   - artistIDs: The credited artists' client ids.
    ///   - inLibrary: Whether the caller's personal library holds the album.
    ///   - albumType: The release type, when known.
    public init(
        id: String,
        title: String,
        artistLine: String = "",
        edition: String? = nil,
        year: Int? = nil,
        sortName: String? = nil,
        artistIDs: [String] = [],
        inLibrary: Bool = true,
        albumType: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artistLine = artistLine
        self.edition = edition
        self.year = year
        self.sortName = sortName
        self.artistIDs = artistIDs
        self.inLibrary = inLibrary
        self.albumType = albumType
    }

    /// Returns a copy with a new library membership.
    ///
    /// - Parameter inLibrary: Whether the caller's personal library holds it.
    /// - Returns: An album with every other field unchanged.
    package func withInLibrary(_ inLibrary: Bool) -> Album {
        Album(
            id: id,
            title: title,
            artistLine: artistLine,
            edition: edition,
            year: year,
            sortName: sortName,
            artistIDs: artistIDs,
            inLibrary: inLibrary,
            albumType: albumType
        )
    }
}

/// An artist as the library lists it.
public struct Artist: Codable, Hashable, Sendable, Identifiable {
    /// The artist's client id (`ar_...`).
    public let id: String
    /// The artist's display name.
    public let name: String
    /// The index letter or group the server filed the artist under.
    public let indexTitle: String
    /// Whether the caller's personal library holds the artist.
    public let inLibrary: Bool

    /// Creates an artist.
    ///
    /// - Parameters:
    ///   - id: The artist's client id.
    ///   - name: The artist's display name.
    ///   - indexTitle: The index letter or group.
    ///   - inLibrary: Whether the caller's personal library holds the artist.
    public init(id: String, name: String, indexTitle: String = "#", inLibrary: Bool = true) {
        self.id = id
        self.name = name
        self.indexTitle = indexTitle
        self.inLibrary = inLibrary
    }

    /// Returns a copy with a new library membership.
    ///
    /// - Parameter inLibrary: Whether the caller's personal library holds it.
    /// - Returns: An artist with every other field unchanged.
    package func withInLibrary(_ inLibrary: Bool) -> Artist {
        Artist(id: id, name: name, indexTitle: indexTitle, inLibrary: inLibrary)
    }
}

/// One recently played item.
public struct RecentItem: Codable, Hashable, Sendable, Identifiable {
    /// What kind of item was played.
    public enum Kind: String, Codable, Hashable, Sendable {
        /// An album.
        case album
        /// An artist.
        case artist
        /// A playlist.
        case playlist
        /// A radio station.
        case station
    }

    /// What kind of item this is.
    public let kind: Kind
    /// The item's client id.
    public let itemID: String
    /// The item's title.
    public let title: String
    /// The line below the title.
    public let subtitle: String
    /// When the caller last chose the item.
    public let playedAt: Date
    /// Up to eight cover client ids of a playlist item.
    public let covers: [String]
    /// How many songs a playlist item holds.
    public let songCount: Int?
    /// The edition label of an album item, when known.
    public let edition: String?
    /// The release year of an album item, when known.
    public let year: Int?

    /// A stable id across kinds.
    public var id: String { "\(kind.rawValue):\(itemID)" }

    /// The station card of a station item, rebuilt from the stored fields.
    public var station: Station? {
        guard kind == .station, let seed = StationSeed(key: itemID) else { return nil }
        return Station(seed: seed, title: title, subtitle: subtitle, covers: covers)
    }

    /// Creates a recent item.
    ///
    /// - Parameters:
    ///   - kind: What kind of item this is.
    ///   - itemID: The item's client id.
    ///   - title: The item's title.
    ///   - subtitle: The line below the title.
    ///   - playedAt: When the caller last chose the item.
    ///   - covers: Up to eight cover client ids of a playlist item.
    ///   - songCount: How many songs a playlist item holds.
    ///   - edition: The edition label of an album item.
    ///   - year: The release year of an album item.
    public init(
        kind: Kind,
        itemID: String,
        title: String,
        subtitle: String = "",
        playedAt: Date,
        covers: [String] = [],
        songCount: Int? = nil,
        edition: String? = nil,
        year: Int? = nil
    ) {
        self.kind = kind
        self.itemID = itemID
        self.title = title
        self.subtitle = subtitle
        self.playedAt = playedAt
        self.covers = covers
        self.songCount = songCount
        self.edition = edition
        self.year = year
    }
}

/// The order the server's song list is sorted in.
public enum SongSort: String, Codable, Hashable, Sendable, CaseIterable {
    /// By title, from A to Z.
    case title
    /// By artist, from A to Z.
    case artist
    /// By album, from A to Z.
    case album
    /// By when the song was added, newest first.
    case added
    /// By how often it was played, most first.
    case played
    /// By release year, newest first.
    case year
}

/// Which songs a song list shows and the order they are in.
///
/// A genre replaces the sort, and a sort clears the genre, as on the web.
public enum SongOrder: Codable, Hashable, Sendable {
    /// Every song, in a sort order.
    case sorted(SongSort)
    /// The songs of one genre, in the server's genre order.
    case genre(String)
}

/// The order an album list is sorted in.
public enum AlbumSort: String, Codable, Hashable, Sendable, CaseIterable {
    /// By album title, from A to Z.
    case name
    /// By artist, from A to Z.
    case artist
    /// By when the album was added, newest first.
    case newest
    /// By when the album was last played, most recent first.
    case recent
    /// By how often the album was played, most first.
    case frequent
    /// By rating, highest first.
    case highest
    /// The liked albums.
    case starred
    /// By release year, newest first.
    case year
    /// In a random order.
    case random
}

/// Which albums an album list shows and the order they are in.
///
/// A genre replaces the sort, and a sort clears the genre, as on the web.
public enum AlbumOrder: Codable, Hashable, Sendable {
    /// Every album, in a sort order.
    case sorted(AlbumSort)
    /// The albums of one genre.
    case genre(String)
}

/// The order an artist list is sorted in.
public enum ArtistSort: String, Codable, Hashable, Sendable, CaseIterable {
    /// From A to Z.
    case name
    /// By when the artist was added, newest first.
    case added
    /// By how often the artist was played, most first.
    case played
}

/// One genre and how many items it holds.
public struct Genre: Codable, Hashable, Sendable {
    /// The genre's name as the server spells it.
    public let name: String
    /// How many songs of the genre the server holds.
    public let songCount: Int
    /// How many albums of the genre the server holds.
    public let albumCount: Int

    /// Creates a genre.
    ///
    /// - Parameters:
    ///   - name: The genre's name.
    ///   - songCount: How many songs it holds.
    ///   - albumCount: How many albums it holds.
    public init(name: String, songCount: Int = 0, albumCount: Int = 0) {
        self.name = name
        self.songCount = songCount
        self.albumCount = albumCount
    }
}

/// One kind of entity a search asks for.
public enum SearchKind: String, Codable, Hashable, Sendable, CaseIterable {
    /// Artists.
    case artists
    /// Albums.
    case albums
    /// Songs.
    case tracks
}

/// A list of songs the server can queue for the caller.
public enum SongCollection: Hashable, Sendable {
    /// The caller's liked songs.
    case liked
    /// One playlist's songs.
    case playlist(String)
    /// One album's tracks.
    case album(String)
    /// One artist's songs.
    case artist(String)
    /// The caller's library songs, in a chosen order.
    case library(SongOrder)
    /// An artist's top songs, up to 100.
    case artistTop(String)
    /// An artist's top five songs, as the artist page previews them.
    case artistPreview(String)
    /// A random set of library songs.
    case random
    /// Every song wanted for download, once each, by title.
    case downloaded

    /// The collection's stable key, used by the queue endpoint and the database.
    public var key: String {
        switch self {
        case .liked: return "liked"
        case .playlist(let id): return "playlist:\(id)"
        case .album(let id): return "album:\(id)"
        case .artist(let id): return "artist:\(id)"
        case .library(.sorted(let sort)): return "songs:\(sort.rawValue)"
        case .library(.genre(let name)): return "songs:genre:\(name)"
        case .artistTop(let id): return "artist-top:\(id)"
        case .artistPreview(let id): return "artist-preview:\(id)"
        case .random: return "random"
        case .downloaded: return "downloaded"
        }
    }

    /// What a station started from this collection is seeded with: the album,
    /// artist or playlist itself, and nil for the other collections.
    package var stationSeed: StationSeed? {
        switch self {
        case .album(let id): return .album(id)
        case .artist(let id): return .artist(id)
        case .playlist(let id): return .playlist(id)
        case .liked, .library, .artistTop, .artistPreview, .random, .downloaded:
            return nil
        }
    }

    /// Where a queue started from this collection is recorded in Recently
    /// Played.
    ///
    /// - Parameter song: The song playback starts at, when one is known.
    /// - Returns: The collection itself for a playlist, album or artist; the
    ///   picked song for every other collection, or nil when none is known.
    public func playSource(startingAt song: Song?) -> PlaySource? {
        switch self {
        case .playlist(let id): return .playlist(id)
        case .album(let id): return .album(id)
        case .artist(let id): return .artist(id)
        case .liked, .library, .artistTop, .artistPreview, .random, .downloaded:
            return song.map { .track($0.id) }
        }
    }
}

/// Where a player queue came from, for Recently Played.
public enum PlaySource: Hashable, Sendable {
    /// One playlist.
    case playlist(String)
    /// One album.
    case album(String)
    /// One artist.
    case artist(String)
    /// One song picked on its own.
    case track(String)
    /// A station started from one seed.
    case station(StationSeed)
}

/// What the player does at the end of a song.
public enum RepeatMode: String, Codable, Hashable, Sendable, CaseIterable {
    /// Stop at the end of the queue.
    case off
    /// Play the queue again.
    case all
    /// Play the current song again.
    case one
}

/// The player's shuffle and repeat choices.
public struct PlayerSettings: Codable, Hashable, Sendable {
    /// Whether the queue plays in shuffled order.
    public var isShuffled: Bool
    /// What the player does at the end of a song.
    public var repeatMode: RepeatMode

    /// Creates player settings.
    ///
    /// - Parameters:
    ///   - isShuffled: Whether the queue plays shuffled.
    ///   - repeatMode: What the player does at the end of a song.
    public init(isShuffled: Bool = false, repeatMode: RepeatMode = .off) {
        self.isShuffled = isShuffled
        self.repeatMode = repeatMode
    }
}

/// A counted play waiting to be sent to the server.
public struct PendingPlay: Codable, Hashable, Sendable, Identifiable {
    /// The play's id, stable across retries.
    public let id: String
    /// The played song's client id.
    public let songID: String
    /// When the song started playing.
    public let startedAt: Date
    /// How many sends were refused.
    public let attempts: Int

    /// Creates a pending play.
    ///
    /// - Parameters:
    ///   - id: The play's id.
    ///   - songID: The played song's client id.
    ///   - startedAt: When the song started playing.
    ///   - attempts: How many sends were refused.
    public init(id: String, songID: String, startedAt: Date, attempts: Int = 0) {
        self.id = id
        self.songID = songID
        self.startedAt = startedAt
        self.attempts = attempts
    }
}

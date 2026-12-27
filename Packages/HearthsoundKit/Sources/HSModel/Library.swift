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

    /// Creates a playlist.
    ///
    /// - Parameters:
    ///   - id: The playlist's client id.
    ///   - name: The playlist's name.
    ///   - songCount: How many songs the playlist holds.
    ///   - duration: The total playing time in seconds.
    ///   - changed: The server's change timestamp.
    public init(id: String, name: String, songCount: Int = 0, duration: TimeInterval = 0, changed: String = "") {
        self.id = id
        self.name = name
        self.songCount = songCount
        self.duration = duration
        self.changed = changed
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
    public init(
        id: String,
        title: String,
        artistLine: String = "",
        edition: String? = nil,
        year: Int? = nil,
        sortName: String? = nil,
        artistIDs: [String] = []
    ) {
        self.id = id
        self.title = title
        self.artistLine = artistLine
        self.edition = edition
        self.year = year
        self.sortName = sortName
        self.artistIDs = artistIDs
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

    /// Creates an artist.
    ///
    /// - Parameters:
    ///   - id: The artist's client id.
    ///   - name: The artist's display name.
    ///   - indexTitle: The index letter or group.
    public init(id: String, name: String, indexTitle: String = "#") {
        self.id = id
        self.name = name
        self.indexTitle = indexTitle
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

    /// A stable id across kinds.
    public var id: String { "\(kind.rawValue):\(itemID)" }

    /// Creates a recent item.
    ///
    /// - Parameters:
    ///   - kind: What kind of item this is.
    ///   - itemID: The item's client id.
    ///   - title: The item's title.
    ///   - subtitle: The line below the title.
    ///   - playedAt: When the caller last chose the item.
    public init(kind: Kind, itemID: String, title: String, subtitle: String = "", playedAt: Date) {
        self.kind = kind
        self.itemID = itemID
        self.title = title
        self.subtitle = subtitle
        self.playedAt = playedAt
    }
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

    /// The collection's stable key, used by the queue endpoint and the database.
    public var key: String {
        switch self {
        case .liked: return "liked"
        case .playlist(let id): return "playlist:\(id)"
        case .album(let id): return "album:\(id)"
        case .artist(let id): return "artist:\(id)"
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

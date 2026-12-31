// SPDX-License-Identifier: MPL-2.0
// Radio: station seeds, station cards, the player's station session and radio requests.
import Foundation

/// What a station is built from.
public enum StationSeed: Codable, Hashable, Sendable {
    /// One song.
    case track(String)
    /// One artist.
    case artist(String)
    /// One album.
    case album(String)
    /// One playlist.
    case playlist(String)
    /// One genre.
    case genre(String)

    /// The entity id itself, or "genre:<name>" for a genre.
    public var key: String {
        switch self {
        case .track(let id), .artist(let id), .album(let id), .playlist(let id):
            return id
        case .genre(let name):
            return "genre:\(name)"
        }
    }

    /// Creates a seed from its key.
    ///
    /// - Parameter key: The entity id with its `tr_`, `ar_`, `al_` or `pl_`
    ///   prefix, or "genre:<name>".
    /// - Returns: The seed, or nil for a key of an unknown shape.
    public init?(key: String) {
        if key.hasPrefix("genre:") {
            let name = String(key.dropFirst("genre:".count))
            guard !name.isEmpty else { return nil }
            self = .genre(name)
        } else if key.hasPrefix("tr_"), key.count > 3 {
            self = .track(key)
        } else if key.hasPrefix("ar_"), key.count > 3 {
            self = .artist(key)
        } else if key.hasPrefix("al_"), key.count > 3 {
            self = .album(key)
        } else if key.hasPrefix("pl_"), key.count > 3 {
            self = .playlist(key)
        } else {
            return nil
        }
    }

    /// The seed kind as the server names it.
    package var kind: String {
        switch self {
        case .track: return "track"
        case .artist: return "artist"
        case .album: return "album"
        case .playlist: return "playlist"
        case .genre: return "genre"
        }
    }

    /// Creates a seed from the fields the server reports.
    ///
    /// - Parameters:
    ///   - kind: The kind: track, artist, album, playlist or genre.
    ///   - id: The entity id for the four id kinds.
    ///   - genre: The genre name for a genre seed.
    /// - Returns: The seed, or nil for an unknown kind or a missing value.
    package init?(kind: String, id: String?, genre: String?) {
        switch kind {
        case "track":
            guard let id, !id.isEmpty else { return nil }
            self = .track(id)
        case "artist":
            guard let id, !id.isEmpty else { return nil }
            self = .artist(id)
        case "album":
            guard let id, !id.isEmpty else { return nil }
            self = .album(id)
        case "playlist":
            guard let id, !id.isEmpty else { return nil }
            self = .playlist(id)
        case "genre":
            guard let genre, !genre.isEmpty else { return nil }
            self = .genre(genre)
        default:
            return nil
        }
    }

    /// The entity id of an id seed; nil for a genre.
    package var entityID: String? {
        switch self {
        case .track(let id), .artist(let id), .album(let id), .playlist(let id):
            return id
        case .genre:
            return nil
        }
    }

    /// The genre name of a genre seed; nil otherwise.
    package var genreName: String? {
        if case .genre(let name) = self { return name }
        return nil
    }

    /// A genre seed with the name as the server folds genres: trimmed and lowercased.
    ///
    /// - Parameter name: The genre name as shown or stored.
    /// - Returns: The genre seed the server matches.
    package static func foldedGenre(_ name: String) -> StationSeed {
        .genre(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

/// One station card: a Recommended Station or a station built from a seed.
public struct Station: Codable, Hashable, Sendable, Identifiable {
    /// What the station is built from.
    public let seed: StationSeed
    /// The station title.
    public let title: String
    /// The line below the title.
    public let subtitle: String
    /// Up to four cover client ids for the mosaic.
    public let covers: [String]

    /// A stable id across stations.
    public var id: String { seed.key }

    /// Creates a station.
    ///
    /// - Parameters:
    ///   - seed: What the station is built from.
    ///   - title: The station title.
    ///   - subtitle: The line below the title.
    ///   - covers: Up to four cover client ids.
    public init(seed: StationSeed, title: String, subtitle: String = "", covers: [String] = []) {
        self.seed = seed
        self.title = title
        self.subtitle = subtitle
        self.covers = covers
    }
}

/// The station the player follows; a nil seed is Autoplay.
public struct StationSession: Codable, Hashable, Sendable {
    /// The station's server session id (`rs_...`).
    public let id: String
    /// The seed the station was started from, or nil for Autoplay.
    public let seed: StationSeed?
    /// The station title as the server sent it.
    public let title: String
    /// Whether the server said the station has no more songs.
    public var isExhausted: Bool

    /// Creates a station session.
    ///
    /// - Parameters:
    ///   - id: The station's server session id.
    ///   - seed: The seed, or nil for Autoplay.
    ///   - title: The station title.
    ///   - isExhausted: Whether the station ran out of songs.
    package init(id: String, seed: StationSeed?, title: String, isExhausted: Bool = false) {
        self.id = id
        self.seed = seed
        self.title = title
        self.isExhausted = isExhausted
    }
}

/// The listener's Autoplay and artist-spacing choices.
public struct RadioPreferences: Codable, Hashable, Sendable {
    /// Whether a queue that ends keeps playing with a station built from it.
    public var isAutoplayOn: Bool
    /// How many songs play on a station before the same artist comes back, 1 to 10.
    public var artistSpacing: Int

    /// Creates radio preferences.
    ///
    /// - Parameters:
    ///   - isAutoplayOn: Whether Autoplay is on; off by default.
    ///   - artistSpacing: How many songs play before an artist returns; 4 by default.
    public init(isAutoplayOn: Bool = false, artistSpacing: Int = 4) {
        self.isAutoplayOn = isAutoplayOn
        self.artistSpacing = artistSpacing
    }

    /// The lowest artist spacing the server accepts.
    public static let minimumSpacing = 1
    /// The highest artist spacing the server accepts.
    public static let maximumSpacing = 10

    /// Clamps a spacing value into the range the server accepts.
    ///
    /// - Parameter spacing: The spacing to clamp.
    /// - Returns: The spacing clamped to 1 to 10.
    public static func clampedSpacing(_ spacing: Int) -> Int {
        min(max(spacing, minimumSpacing), maximumSpacing)
    }
}

/// What a radio request asks the server to build a station from.
package enum RadioSeed: Hashable, Sendable {
    /// A listener's station built from one entity.
    case station(StationSeed)
    /// Autoplay's station built from the songs that just played, newest first.
    case queue([String])
}

/// A started station and the first songs the server served for it.
package struct StartedStation: Sendable {
    /// The station session.
    package let session: StationSession
    /// The first songs, ready to play.
    package let songs: [Song]

    /// Creates a started station.
    package init(session: StationSession, songs: [Song]) {
        self.session = session
        self.songs = songs
    }
}

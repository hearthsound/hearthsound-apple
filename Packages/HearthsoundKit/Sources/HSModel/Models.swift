// SPDX-License-Identifier: MPL-2.0
// Models: ids, songs, availability, quality, acquisitions, accounts, errors and versions.
import Foundation

/// The server's stored state of a track.
///
/// Unknown wire values decode to a value that keeps the raw string, so a new
/// server state never fails a response.
public struct Availability: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    /// The wire value.
    public let rawValue: String

    /// Creates an availability from a wire value, known or not.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// A permanent managed file exists on the server.
    public static let local = Availability(rawValue: "local")
    /// An evictable managed file exists on the server.
    public static let cached = Availability(rawValue: "cached")
    /// An acquisition is in flight for the track.
    public static let acquiring = Availability(rawValue: "acquiring")
    /// The track exists in a catalog only; the server holds no file.
    public static let remote = Availability(rawValue: "remote")
    /// The last acquisition failed and the track waits for its cooldown.
    public static let unavailable = Availability(rawValue: "unavailable")

    /// Whether the server holds a playable file for the track.
    public var isStored: Bool {
        self == .local || self == .cached
    }

    /// The wire value.
    public var description: String { rawValue }

    /// Decodes the single string value.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        rawValue = try container.decode(String.self)
    }

    /// Encodes the single string value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The lifecycle state of one acquisition.
public struct AcquisitionState: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    /// The wire value.
    public let rawValue: String

    /// Creates a state from a wire value, known or not.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// Admitted and waiting for a worker slot or an acquisition source.
    public static let queued = AcquisitionState(rawValue: "queued")
    /// Resolving the wanted track to canonical identifiers.
    public static let resolving = AcquisitionState(rawValue: "resolving")
    /// Searching the acquisition instances for a candidate.
    public static let searching = AcquisitionState(rawValue: "searching")
    /// Downloading an accepted candidate.
    public static let downloading = AcquisitionState(rawValue: "downloading")
    /// Verifying the downloaded file.
    public static let verifying = AcquisitionState(rawValue: "verifying")
    /// Importing the verified file into managed storage.
    public static let importing = AcquisitionState(rawValue: "importing")
    /// Imported; the track has a managed file.
    public static let completed = AcquisitionState(rawValue: "completed")
    /// No verified file could be produced.
    public static let failed = AcquisitionState(rawValue: "failed")
    /// A user or the platform cancelled the acquisition.
    public static let cancelled = AcquisitionState(rawValue: "cancelled")

    /// Whether no further state change can arrive.
    public var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled
    }

    /// The wire value.
    public var description: String { rawValue }

    /// Decodes the single string value.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        rawValue = try container.decode(String.self)
    }

    /// Encodes the single string value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Why an acquisition failed.
public struct FailureReason: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    /// The wire value.
    public let rawValue: String

    /// Creates a reason from a wire value, known or not.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// No candidate was found.
    public static let noCandidates = FailureReason(rawValue: "no-candidates")
    /// Candidates were found but none had an acceptable quality.
    public static let noAcceptableQuality = FailureReason(rawValue: "no-acceptable-quality")
    /// Every candidate failed to download.
    public static let allCandidatesFailed = FailureReason(rawValue: "all-candidates-failed")
    /// A downloaded file failed verification.
    public static let verificationFailed = FailureReason(rawValue: "verification-failed")
    /// The acquisition backend did not answer.
    public static let backendUnavailable = FailureReason(rawValue: "backend-unavailable")
    /// The account's acquisition quota is spent.
    public static let quotaExceeded = FailureReason(rawValue: "quota-exceeded")
    /// The account may not acquire.
    public static let permissionDenied = FailureReason(rawValue: "permission-denied")
    /// The search or download timed out.
    public static let timeout = FailureReason(rawValue: "timeout")
    /// The acquisition was cancelled.
    public static let cancelled = FailureReason(rawValue: "cancelled")

    /// The wire value.
    public var description: String { rawValue }

    /// Decodes the single string value.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        rawValue = try container.decode(String.self)
    }

    /// Encodes the single string value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Why an acquisition waits for a download source.
public struct ParkReason: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    /// The wire value.
    public let rawValue: String

    /// Creates a park reason from a wire value, known or not.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// The server has no acquisition source configured.
    public static let noSource = ParkReason(rawValue: "no-source")
    /// Every acquisition source is unavailable right now.
    public static let sourceUnavailable = ParkReason(rawValue: "source-unavailable")

    /// The wire value.
    public var description: String { rawValue }

    /// Decodes the single string value.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        rawValue = try container.decode(String.self)
    }

    /// Encodes the single string value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The priority an acquisition is requested at.
public struct AcquisitionPriority: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    /// The wire value.
    public let rawValue: String

    /// Creates a priority from a wire value, known or not.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// A listener is waiting for the audio now.
    public static let play = AcquisitionPriority(rawValue: "play")
    /// The acquisition is for the next queue item.
    public static let next = AcquisitionPriority(rawValue: "next")
    /// The acquisition is for a later queue item or a save.
    public static let queue = AcquisitionPriority(rawValue: "queue")
    /// The acquisition is for scheduled work.
    public static let background = AcquisitionPriority(rawValue: "background")

    /// The wire value.
    public var description: String { rawValue }

    /// Decodes the single string value.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        rawValue = try container.decode(String.self)
    }

    /// Encodes the single string value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The caller's opinion of one song, album or artist.
///
/// A like and a dislike exclude each other; a rating is separate and `0`
/// means unrated.
public struct Feedback: Codable, Hashable, Sendable {
    /// Whether the caller likes the entity.
    public let isLiked: Bool
    /// Whether the caller dislikes the entity.
    public let isDisliked: Bool
    /// The caller's rating from 1 to 5, or 0 when unrated.
    public let rating: Int

    /// Creates a feedback value.
    ///
    /// - Parameters:
    ///   - isLiked: Whether the caller likes the entity.
    ///   - isDisliked: Whether the caller dislikes the entity.
    ///   - rating: The rating from 1 to 5, or 0 when unrated.
    public init(isLiked: Bool = false, isDisliked: Bool = false, rating: Int = 0) {
        self.isLiked = isLiked
        self.isDisliked = isDisliked
        self.rating = rating
    }

    /// Returns a copy with the named fields replaced.
    ///
    /// - Parameters:
    ///   - liked: The new like state, when it changes.
    ///   - disliked: The new dislike state, when it changes.
    ///   - rating: The new rating, when it changes.
    /// - Returns: The feedback with the named fields replaced.
    package func with(liked: Bool? = nil, disliked: Bool? = nil, rating: Int? = nil) -> Feedback {
        Feedback(
            isLiked: liked ?? isLiked,
            isDisliked: disliked ?? isDisliked,
            rating: rating ?? self.rating
        )
    }
}

/// One optimistic change to an entity's feedback or library membership.
///
/// The store applies the change to the rows it holds before the server answers.
package struct EntityChange: Hashable, Sendable {
    /// The entity's client id (`tr_`, `al_` or `ar_`).
    package let id: String
    /// The new feedback, when the change alters it.
    package let feedback: Feedback?
    /// The new library membership, when the change alters it.
    package let inLibrary: Bool?

    /// Creates an entity change.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - feedback: The new feedback, when the change alters it.
    ///   - inLibrary: The new library membership, when the change alters it.
    package init(id: String, feedback: Feedback? = nil, inLibrary: Bool? = nil) {
        self.id = id
        self.feedback = feedback
        self.inLibrary = inLibrary
    }
}

/// One credited artist of a song.
public struct ArtistCredit: Codable, Hashable, Sendable {
    /// The artist's client id.
    public let id: String
    /// The artist's display name.
    public let name: String

    /// Creates an artist credit.
    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// One song, as a search result, a queue item or a page lists it.
public struct Song: Codable, Hashable, Sendable, Identifiable {
    /// The song's client id.
    public let id: String
    /// The title.
    public let title: String
    /// The credited artists, in billing order.
    public let artists: [ArtistCredit]
    /// The album's client id, when the song belongs to an album.
    public let albumID: String?
    /// The album's title, when known.
    public let albumTitle: String?
    /// The duration in seconds, when known.
    public let duration: TimeInterval?
    /// The server's stored state.
    public let availability: Availability
    /// Whether the requesting account's library holds the song.
    public let inLibrary: Bool
    /// Whether the song is marked explicit.
    public let isExplicit: Bool
    /// Whether the server holds artwork for the song.
    public let hasImage: Bool
    /// The caller's opinion of the song.
    public let feedback: Feedback

    /// The artist names joined with commas.
    public var artistLine: String {
        artists.map(\.name).joined(separator: ", ")
    }

    /// The entity id the server holds artwork under.
    ///
    /// A track's image is its album cover, or the track's own image when it
    /// belongs to no album.
    public var artworkID: String { albumID ?? id }

    /// Creates a song.
    public init(
        id: String,
        title: String,
        artists: [ArtistCredit] = [],
        albumID: String? = nil,
        albumTitle: String? = nil,
        duration: TimeInterval? = nil,
        availability: Availability = .unavailable,
        inLibrary: Bool = false,
        isExplicit: Bool = false,
        hasImage: Bool = false,
        feedback: Feedback = Feedback()
    ) {
        self.id = id
        self.title = title
        self.artists = artists
        self.albumID = albumID
        self.albumTitle = albumTitle
        self.duration = duration
        self.availability = availability
        self.inLibrary = inLibrary
        self.isExplicit = isExplicit
        self.hasImage = hasImage
        self.feedback = feedback
    }

    /// Returns a copy of the song with a new availability.
    ///
    /// - Parameter availability: The server's stored state.
    /// - Returns: A song with every other field unchanged.
    package func withAvailability(_ availability: Availability) -> Song {
        Song(
            id: id,
            title: title,
            artists: artists,
            albumID: albumID,
            albumTitle: albumTitle,
            duration: duration,
            availability: availability,
            inLibrary: inLibrary,
            isExplicit: isExplicit,
            hasImage: hasImage,
            feedback: feedback
        )
    }

    /// Returns a copy with a new library membership.
    ///
    /// - Parameter inLibrary: Whether the requesting account's library holds it.
    /// - Returns: A song with every other field unchanged.
    package func withInLibrary(_ inLibrary: Bool) -> Song {
        Song(
            id: id,
            title: title,
            artists: artists,
            albumID: albumID,
            albumTitle: albumTitle,
            duration: duration,
            availability: availability,
            inLibrary: inLibrary,
            isExplicit: isExplicit,
            hasImage: hasImage,
            feedback: feedback
        )
    }

    /// Returns a copy of the song with an optimistic feedback or library change.
    ///
    /// - Parameter change: The change to apply.
    /// - Returns: A song with the fields the change names replaced.
    package func applying(_ change: EntityChange) -> Song {
        Song(
            id: id,
            title: title,
            artists: artists,
            albumID: albumID,
            albumTitle: albumTitle,
            duration: duration,
            availability: availability,
            inLibrary: change.inLibrary ?? inLibrary,
            isExplicit: isExplicit,
            hasImage: hasImage,
            feedback: change.feedback ?? feedback
        )
    }
}

/// The quality of a stored audio file.
public struct Quality: Codable, Hashable, Sendable {
    /// The format name, such as `flac`.
    public let format: String?
    /// The bitrate in kilobits per second.
    public let bitrateKbps: Int?
    /// The sample rate in hertz.
    public let sampleRate: Int?
    /// The bit depth in bits.
    public let bitDepth: Int?
    /// Whether the format is lossless.
    public let lossless: Bool?

    /// Creates a quality description.
    public init(
        format: String? = nil,
        bitrateKbps: Int? = nil,
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        lossless: Bool? = nil
    ) {
        self.format = format
        self.bitrateKbps = bitrateKbps
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.lossless = lossless
    }
}

/// The media file the server holds for a song.
public struct StoredFile: Codable, Hashable, Sendable {
    /// The MIME type of the file.
    public let contentType: String
    /// The file suffix without a dot.
    public let suffix: String
    /// The file size in bytes.
    public let size: Int64
    /// The duration in seconds.
    public let duration: TimeInterval
    /// The quality of the file, when the server reports it.
    public let quality: Quality?
    /// The number of audio channels; 0 when the server could not read it.
    public let channels: Int?

    /// Creates a stored-file description.
    public init(
        contentType: String,
        suffix: String,
        size: Int64,
        duration: TimeInterval,
        quality: Quality? = nil,
        channels: Int? = nil
    ) {
        self.contentType = contentType
        self.suffix = suffix
        self.size = size
        self.duration = duration
        self.quality = quality
        self.channels = channels
    }
}

/// The queue and position the server saved for the account.
package struct SavedQueue: Sendable, Equatable {
    /// The songs in play order.
    package let songs: [Song]
    /// The index of the saved current song in `songs`.
    package let currentIndex: Int
    /// How far into that song playback was, in seconds.
    package let position: TimeInterval
    /// The client that saved the queue, when the server names it.
    package let changedBy: String?

    /// Creates a saved queue.
    ///
    /// - Parameters:
    ///   - songs: The songs in play order.
    ///   - currentIndex: The index of the saved current song.
    ///   - position: How far into that song playback was, in seconds.
    ///   - changedBy: The client that saved it, when known.
    package init(songs: [Song], currentIndex: Int, position: TimeInterval, changedBy: String?) {
        self.songs = songs
        self.currentIndex = currentIndex
        self.position = position
        self.changedBy = changedBy
    }
}

/// What the server reports for one song: the song row and, when it has a stored file, that file.
public struct SongLookup: Hashable, Sendable {
    /// The song as the server describes it now.
    public let song: Song
    /// The stored file, or nil when the server holds none.
    public let file: StoredFile?

    /// Creates a lookup result.
    ///
    /// - Parameters:
    ///   - song: The song row.
    ///   - file: The stored file, or nil when the server holds none.
    public init(song: Song, file: StoredFile?) {
        self.song = song
        self.file = file
    }
}

/// One acquisition, as the server's acquisition endpoints report it.
public struct Acquisition: Codable, Hashable, Sendable, Identifiable {
    /// The acquisition's client id.
    public let id: String
    /// The client id of the track or album the acquisition targets.
    public let targetID: String
    /// The lifecycle state.
    public let state: AcquisitionState
    /// Progress from 0 to 100, when the backend reports it.
    public let percent: Int?
    /// Whether the acquisition waits for an acquisition source.
    public let awaitingSource: Bool
    /// Why it waits for a source, when the server names a cause.
    public let parkReason: ParkReason?
    /// Whether a fast-start copy is playable now.
    public let fastStart: Bool
    /// Whether the acquisition's own download is playable while it grows.
    public let progressive: Bool
    /// Why the acquisition failed, once it has.
    public let failureReason: FailureReason?
    /// What the server tried, for a failed acquisition.
    public let failureDetail: String?

    /// Creates an acquisition description.
    public init(
        id: String,
        targetID: String,
        state: AcquisitionState,
        percent: Int? = nil,
        awaitingSource: Bool = false,
        parkReason: ParkReason? = nil,
        fastStart: Bool = false,
        progressive: Bool = false,
        failureReason: FailureReason? = nil,
        failureDetail: String? = nil
    ) {
        self.id = id
        self.targetID = targetID
        self.state = state
        self.percent = percent
        self.awaitingSource = awaitingSource
        self.parkReason = parkReason
        self.fastStart = fastStart
        self.progressive = progressive
        self.failureReason = failureReason
        self.failureDetail = failureDetail
    }
}

/// A signed-in server account, as stored on the device.
/// One address a server answers at, with its pinned certificate key.
public struct ServerEndpoint: Codable, Hashable, Sendable {
    /// The server base address.
    public var address: URL
    /// The SHA-256 of the pinned server public key, when the certificate was trusted.
    public var pinnedKeySHA256: String?

    /// Creates an endpoint.
    ///
    /// - Parameters:
    ///   - address: The server base address.
    ///   - pinnedKeySHA256: The pinned public key hash, when the certificate was trusted.
    public init(address: URL, pinnedKeySHA256: String? = nil) {
        self.address = address
        self.pinnedKeySHA256 = pinnedKeySHA256
    }
}

public struct Account: Codable, Hashable, Sendable, Identifiable {
    /// The account's id: a lowercase UUID.
    public let id: String
    /// The server address in use.
    public var address: URL
    /// The server user's id.
    public var userID: String
    /// The username used to sign in.
    public var username: String
    /// The user's display name.
    public var displayName: String
    /// The id of this device's API key, when known.
    public var keyID: String?
    /// Whether the account is an administrator.
    public var isAdmin: Bool
    /// Whether the account may acquire new songs.
    public var canAcquire: Bool
    /// Whether the account may download songs.
    public var canDownload: Bool
    /// Whether the account may upload songs.
    public var canUpload: Bool
    /// The server version last seen.
    public var serverVersion: ServerVersion
    /// Every address of this server, in the order the app tries them.
    public var addresses: [ServerEndpoint]

    /// The SHA-256 of the pinned server public key of the address in use, when the certificate was trusted.
    public var pinnedKeySHA256: String? {
        get { addresses.first { $0.address == address }?.pinnedKeySHA256 }
        set {
            if let index = addresses.firstIndex(where: { $0.address == address }) {
                addresses[index].pinnedKeySHA256 = newValue
            } else if let newValue {
                addresses.append(ServerEndpoint(address: address, pinnedKeySHA256: newValue))
            }
        }
    }

    /// Creates an account description.
    public init(
        id: String,
        address: URL,
        userID: String,
        username: String,
        displayName: String,
        keyID: String?,
        isAdmin: Bool,
        canAcquire: Bool,
        canDownload: Bool,
        canUpload: Bool,
        pinnedKeySHA256: String? = nil,
        serverVersion: ServerVersion,
        addresses: [ServerEndpoint]? = nil
    ) {
        self.id = id
        self.address = address
        self.userID = userID
        self.username = username
        self.displayName = displayName
        self.keyID = keyID
        self.isAdmin = isAdmin
        self.canAcquire = canAcquire
        self.canDownload = canDownload
        self.canUpload = canUpload
        self.serverVersion = serverVersion
        self.addresses = addresses
            ?? [ServerEndpoint(address: address, pinnedKeySHA256: pinnedKeySHA256)]
    }

    /// Decodes an account, adding the address list an older account file lacks.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        address = try container.decode(URL.self, forKey: .address)
        userID = try container.decode(String.self, forKey: .userID)
        username = try container.decode(String.self, forKey: .username)
        displayName = try container.decode(String.self, forKey: .displayName)
        keyID = try container.decodeIfPresent(String.self, forKey: .keyID)
        isAdmin = try container.decode(Bool.self, forKey: .isAdmin)
        canAcquire = try container.decode(Bool.self, forKey: .canAcquire)
        canDownload = try container.decode(Bool.self, forKey: .canDownload)
        canUpload = try container.decode(Bool.self, forKey: .canUpload)
        serverVersion = try container.decode(ServerVersion.self, forKey: .serverVersion)
        let oldPin = try container.decodeIfPresent(String.self, forKey: .pinnedKeySHA256)
        let stored = try container.decodeIfPresent([ServerEndpoint].self, forKey: .addresses)
        if let stored, !stored.isEmpty {
            addresses = stored
        } else {
            addresses = [ServerEndpoint(address: address, pinnedKeySHA256: oldPin)]
        }
    }

    /// Writes the account, including its address list and the pin of the address in use.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(address, forKey: .address)
        try container.encode(userID, forKey: .userID)
        try container.encode(username, forKey: .username)
        try container.encode(displayName, forKey: .displayName)
        try container.encodeIfPresent(keyID, forKey: .keyID)
        try container.encode(isAdmin, forKey: .isAdmin)
        try container.encode(canAcquire, forKey: .canAcquire)
        try container.encode(canDownload, forKey: .canDownload)
        try container.encode(canUpload, forKey: .canUpload)
        try container.encodeIfPresent(pinnedKeySHA256, forKey: .pinnedKeySHA256)
        try container.encode(serverVersion, forKey: .serverVersion)
        try container.encode(addresses, forKey: .addresses)
    }

    /// The stored keys of an account.
    private enum CodingKeys: String, CodingKey {
        case id, address, userID, username, displayName, keyID, isAdmin, canAcquire, canDownload, canUpload
        case pinnedKeySHA256, serverVersion, addresses
    }
}

/// A Hearthsound server version of the form `major.minor.patch`.
public struct ServerVersion: Codable, Hashable, Comparable, Sendable, CustomStringConvertible {
    /// The major version.
    public let major: Int
    /// The minor version.
    public let minor: Int
    /// The patch version.
    public let patch: Int

    /// The oldest server version this app supports.
    public static let minimum = ServerVersion(major: 0, minor: 7, patch: 2)

    /// Creates a version from its components.
    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parses a version string, ignoring any `-` or `+` suffix.
    public init?(_ string: String) {
        var core = string
        if let cut = core.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            core = String(core[..<cut])
        }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3,
              let major = Int(parts[0]),
              let minor = Int(parts[1]),
              let patch = Int(parts[2]),
              major >= 0, minor >= 0, patch >= 0
        else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Orders versions component by component.
    public static func < (lhs: ServerVersion, rhs: ServerVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    /// The version as `major.minor.patch`.
    public var description: String {
        "\(major).\(minor).\(patch)"
    }
}

/// What the certificate sheet shows for an untrusted server certificate.
public struct CertificateDetails: Codable, Hashable, Sendable {
    /// The certificate's subject summary.
    public let name: String
    /// The start of the validity period.
    public let validFrom: Date
    /// The end of the validity period.
    public let validUntil: Date
    /// The SHA-256 of the DER-encoded certificate.
    public let fingerprintSHA256: String
    /// The SHA-256 of the public key's external representation.
    public let publicKeySHA256: String

    /// Creates certificate details.
    public init(
        name: String,
        validFrom: Date,
        validUntil: Date,
        fingerprintSHA256: String,
        publicKeySHA256: String
    ) {
        self.name = name
        self.validFrom = validFrom
        self.validUntil = validUntil
        self.fingerprintSHA256 = fingerprintSHA256
        self.publicKeySHA256 = publicKeySHA256
    }
}

/// The one error type the transport, API clients and playback report.
///
/// It never carries a URL or an underlying error, so it is safe to log and
/// compare.
public enum HSError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The device has no network connection.
    case offline
    /// The server did not answer.
    case unreachable
    /// The server presented a certificate that is not trusted.
    case untrustedCertificate(CertificateDetails, changed: Bool)
    /// The local network permission was denied.
    case localNetworkDenied
    /// The key or password is not accepted.
    case unauthorized
    /// The account may not do this, when the server names a reason.
    case forbidden(reason: String?)
    /// The item does not exist.
    case notFound
    /// Too many requests; retry after the given seconds when known.
    case rateLimited(after: TimeInterval?)
    /// The item changed underneath the request.
    case conflict(detail: String?)
    /// The request was not valid.
    case invalid(detail: String?)
    /// The server is unavailable; retry after the given seconds when known.
    case unavailable(after: TimeInterval?)
    /// The server answered with an unmapped status code.
    case server(status: Int)
    /// The address does not host a Hearthsound server.
    case notHearthsound
    /// The server version is below the oldest supported version.
    case serverTooOld(String)
    /// The response could not be decoded.
    case decoding
    /// The server replaced the audio file during a ranged download.
    case sourceReplaced
    /// The work was cancelled.
    case cancelled

    /// The error case name, without associated values or URLs.
    public var description: String {
        switch self {
        case .offline: return "offline"
        case .unreachable: return "unreachable"
        case .untrustedCertificate: return "untrustedCertificate"
        case .localNetworkDenied: return "localNetworkDenied"
        case .unauthorized: return "unauthorized"
        case .forbidden: return "forbidden"
        case .notFound: return "notFound"
        case .rateLimited: return "rateLimited"
        case .conflict: return "conflict"
        case .invalid: return "invalid"
        case .unavailable: return "unavailable"
        case .server(let status): return "server(\(status))"
        case .notHearthsound: return "notHearthsound"
        case .serverTooOld: return "serverTooOld"
        case .decoding: return "decoding"
        case .sourceReplaced: return "sourceReplaced"
        case .cancelled: return "cancelled"
        }
    }
}

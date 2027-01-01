// SPDX-License-Identifier: MPL-2.0
// RestClient: the hand-written Subsonic /rest client, envelope decoding and acquisition calls.
import Foundation
import HSModel
import HSTransport

/// Which stream form a request asks the server for.
package enum Delivery: Sendable, Hashable {
    /// The stored file, served as it is with range support.
    case raw
    /// The server transcodes the file, optionally from an offset.
    case transcode
    /// The file is still growing; the server streams what it has.
    case growing
}

/// The state a playback report tells the server.
package enum PlaybackReportState: String, Sendable {
    /// The song is loading and about to play.
    case starting
    /// The song is playing.
    case playing
    /// The song stopped, paused, ended or failed.
    case stopped
}

/// What the server knows about one entity.
package struct AvailabilityEntry: Sendable, Hashable {
    /// The entity's client id.
    package let id: String
    /// The stored availability state.
    package let state: Availability
    /// Whether the requesting account's library holds the entity.
    package let inLibrary: Bool
    /// The active acquisition's client id, when one is in flight.
    package let acquisitionID: String?
    /// Progress from 0 to 100, when the backend reports it.
    package let percent: Int?
    /// Whether a fast-start copy is playable now.
    package let fastStart: Bool
    /// Whether the acquisition's own download is playable while it grows.
    package let progressive: Bool
    /// Whether the acquisition waits for a download source.
    package let awaitingSource: Bool
    /// Why it waits for a source, when the server names a cause.
    package let parkReason: ParkReason?

    /// Creates an availability entry.
    package init(
        id: String,
        state: Availability,
        inLibrary: Bool,
        acquisitionID: String? = nil,
        percent: Int? = nil,
        fastStart: Bool = false,
        progressive: Bool = false,
        awaitingSource: Bool = false,
        parkReason: ParkReason? = nil
    ) {
        self.id = id
        self.state = state
        self.inLibrary = inLibrary
        self.acquisitionID = acquisitionID
        self.percent = percent
        self.fastStart = fastStart
        self.progressive = progressive
        self.awaitingSource = awaitingSource
        self.parkReason = parkReason
    }
}

/// One page of the album list.
package struct AlbumPage: Sendable, Hashable {
    /// The albums on the page that have an id.
    package let albums: [Album]
    /// How many rows the server sent, including unusable ones.
    package let rowCount: Int
    /// Each album's creation date, by album id, when the server stated one.
    ///
    /// Recently Added keeps the albums created within the last week, which
    /// the album row does not carry.
    package let created: [String: Date]
    /// Each album's opinion and library membership, by album id.
    package let statuses: [String: EntityStatus]

    /// Creates an album page.
    ///
    /// - Parameters:
    ///   - albums: The usable albums on the page.
    ///   - rowCount: How many rows the server sent.
    ///   - created: Each album's creation date, by album id.
    ///   - statuses: Each album's opinion and library membership, by album id.
    package init(
        albums: [Album],
        rowCount: Int,
        created: [String: Date] = [:],
        statuses: [String: EntityStatus] = [:]
    ) {
        self.albums = albums
        self.rowCount = rowCount
        self.created = created
        self.statuses = statuses
    }
}

/// The artists of one artist listing.
package struct ArtistList: Sendable, Hashable {
    /// The artists in the server's order.
    package let artists: [Artist]
    /// Each artist's opinion and library membership, by artist id.
    package let statuses: [String: EntityStatus]

    /// Creates an artist list.
    ///
    /// - Parameters:
    ///   - artists: The artists in the server's order.
    ///   - statuses: Each artist's opinion and library membership, by artist id.
    package init(artists: [Artist], statuses: [String: EntityStatus] = [:]) {
        self.artists = artists
        self.statuses = statuses
    }
}

/// The value a feedback write records.
package enum FeedbackValue: String, Sendable {
    /// The caller likes the entity.
    case like
    /// The caller dislikes the entity.
    case dislike
    /// The caller has no opinion.
    case none
}

/// What the server's vendor `hsGetServerInfo` endpoint reports.
package struct ServerCapabilities: Sendable, Hashable {
    /// One layer and the instances assigned to it.
    package struct Layer: Sendable, Hashable {
        /// The layer name, such as `catalog` or `acquisition`.
        package let name: String
        /// The instance slugs serving the layer, in order.
        package let instances: [String]

        /// Creates a layer entry.
        package init(name: String, instances: [String]) {
            self.name = name
            self.instances = instances
        }
    }

    /// How a pending stream is answered: `wait`, `fail` or `fast`.
    package let pendingMode: String?
    /// Whether catalog search is on.
    package let catalogEnabled: Bool
    /// Whether any acquisition provider is enabled.
    package let acquisitionEnabled: Bool
    /// The layers that have instances.
    package let layers: [Layer]
    /// The vendor features the server implements.
    package let features: [String]

    /// Creates a server capability description.
    package init(
        pendingMode: String?,
        catalogEnabled: Bool,
        acquisitionEnabled: Bool,
        layers: [Layer],
        features: [String]
    ) {
        self.pendingMode = pendingMode
        self.catalogEnabled = catalogEnabled
        self.acquisitionEnabled = acquisitionEnabled
        self.layers = layers
        self.features = features
    }
}

/// The hand-written client for the server's Subsonic `/rest` surface.
///
/// Mutating calls travel as form-encoded POST bodies, so the API key stays out
/// of URLs. Media requests are GETs with the parameters in the query. Every
/// failed envelope maps to an `HSError`.
package struct RestClient: Sendable {
    /// The server connection, including the API key and client name.
    package let connection: ServerConnection
    /// The HTTP client that sends requests.
    package let http: HTTPClient
    /// Whether download requests may use a cellular connection; read when a request is built.
    package var allowsCellularDownloads: @Sendable () -> Bool = { false }

    /// Creates a REST client.
    ///
    /// - Parameters:
    ///   - connection: The server address, API key and client name.
    ///   - http: The HTTP client shared with the rest of the app.
    package init(connection: ServerConnection, http: HTTPClient) {
        self.connection = connection
        self.http = http
    }

    /// Checks that the server answers.
    package func ping() async throws {
        _ = try await send(connection.rest("ping", []))
    }

    /// Builds a GET request for a stored file to download.
    ///
    /// - Parameter id: The song's client id.
    /// - Returns: The download request, with the download timeout and the cellular setting applied.
    package func downloadRequest(id: String) -> URLRequest {
        var request = connection.media("download", [("id", id)])
        request.timeoutInterval = 120
        request.allowsExpensiveNetworkAccess = allowsCellularDownloads()
        return request
    }

    /// Builds a GET request for a download transcoded to Opus.
    ///
    /// - Parameters:
    ///   - id: The song's client id.
    ///   - limitsToStereo: Whether the server mixes the transcode down to two channels.
    /// - Returns: The transcode download request, with the download timeout and the cellular setting applied.
    package func transcodeDownloadRequest(id: String, limitsToStereo: Bool) -> URLRequest {
        var request = streamRequest(id: id, delivery: .transcode, limitsToStereo: limitsToStereo)
        request.timeoutInterval = 120
        request.allowsExpensiveNetworkAccess = allowsCellularDownloads()
        return request
    }

    /// Lists the songs and stored files of one download source.
    ///
    /// - Parameter source: The source whose list is read from the server.
    /// - Returns: The songs with their stored files, in list order.
    /// - Throws: `HSError.invalid` for the downloaded-songs source, or `HSError` when the request fails.
    package func files(in source: DownloadSource) async throws -> [SongLookup] {
        let rows: [ChildRow]
        switch source {
        case .album(let id):
            let body = try await send(connection.rest("getAlbum", [("id", id)]))
            rows = body.album?.song ?? []
        case .playlist(let id):
            let body = try await send(connection.rest("getPlaylist", [("id", id)]))
            rows = body.playlist?.entry ?? []
        case .liked:
            let body = try await send(connection.rest("getStarred2", []))
            rows = body.starred2?.song ?? []
        case .songs:
            throw HSError.invalid(detail: "The downloaded songs list has no server list.")
        }
        return rows.compactMap(Self.lookup(from:))
    }

    /// Identifies a server and reports a redirect without following it.
    ///
    /// Calls `getOpenSubsonicExtensions` with GET and no API key. A 3xx answer returns its resolved
    /// `Location` in `redirect`.
    ///
    /// - Parameters:
    ///   - address: The server base address.
    ///   - http: The HTTP client to use.
    ///   - timeout: How long the request may take, in seconds; ten by default.
    /// - Returns: The type, version and optional redirect.
    package static func identifyDetailed(
        address: URL,
        http: HTTPClient,
        timeout: TimeInterval = 10
    ) async throws -> IdentifyOutcome {
        let connection = ServerConnection(address: address, apiKey: nil, clientName: "hearthsound-ios")
        var request = connection.media("getOpenSubsonicExtensions", [])
        request.timeoutInterval = timeout
        let (data, response) = try await http.data(for: request)
        if (300..<400).contains(response.statusCode) {
            if let location = HTTPHeaderLookup.value("Location", in: response),
               let redirect = URL(string: location, relativeTo: address)?.absoluteURL {
                return IdentifyOutcome(type: nil, version: nil, redirect: redirect)
            }
            throw HSError.server(status: response.statusCode)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw failure(for: response, body: data)
        }
        let body = try decodeBody(data)
        return IdentifyOutcome(type: body.type, version: body.serverVersion, redirect: nil)
    }

    /// Reads a song as the server describes it now.
    ///
    /// Returns nil when the server does not know the id. A song without a stored
    /// file has a nil file (the server sends an empty content type).
    ///
    /// - Parameter id: The song's client id (`tr_...`).
    /// - Returns: The song row and its stored file, or nil when the song is unknown.
    package func song(id: String) async throws -> SongLookup? {
        let body = try await send(connection.rest("getSong", [("id", id)]))
        guard let row = body.song else { return nil }
        return Self.lookup(from: row)
    }

    /// The queue and position another device, or an earlier run, saved on the server.
    ///
    /// An index past the end of the queue answers the last song at the start.
    ///
    /// - Returns: The saved queue, or nil when the account has none.
    package func savedQueue() async throws -> SavedQueue? {
        let body = try await send(connection.rest("getPlayQueueByIndex", []))
        guard let queue = body.playQueueByIndex else { return nil }
        let songs = (queue.entry ?? []).compactMap(Self.song(from:))
        guard !songs.isEmpty else { return nil }
        var index = queue.currentIndex ?? 0
        var position = TimeInterval(max(0, queue.position ?? 0)) / 1000
        if index >= songs.count || index < 0 {
            index = songs.count - 1
            position = 0
        }
        return SavedQueue(songs: songs, currentIndex: index, position: position, changedBy: queue.changedBy)
    }

    /// Saves the playing queue and its position on the server for the account's other devices.
    ///
    /// - Parameters:
    ///   - ids: The song ids in play order.
    ///   - currentIndex: The zero-based index of the current song.
    ///   - position: How far into the current song playback is, in seconds.
    package func savePlayQueueByIndex(ids: [String], currentIndex: Int, position: TimeInterval) async throws {
        var params: [(String, String)] = ids.map { ("id", $0) }
        params.append(("currentIndex", String(max(0, currentIndex))))
        params.append(("position", String(max(0, Int64((position * 1000).rounded())))))
        _ = try await send(connection.rest("savePlayQueueByIndex", params))
    }

    /// Reads the lyrics of a song.
    ///
    /// The first synced document with lines wins, otherwise the first document with lines.
    /// A song without lyrics, or an unknown song (error 70), has nil.
    ///
    /// - Parameter id: The song's client id (`tr_...`).
    /// - Returns: The lyrics, or nil when the song has none.
    package func lyrics(id: String) async throws -> Lyrics? {
        let body: SubsonicBody
        do {
            body = try await send(connection.rest("getLyricsBySongId", [("id", id)]))
        } catch let error as HSError where error == .notFound {
            return nil
        }
        let entries = (body.lyricsList?.structuredLyrics ?? []).filter { !($0.line ?? []).isEmpty }
        guard let entry = entries.first(where: { $0.synced == true }) ?? entries.first else {
            return nil
        }
        return Self.lyrics(from: entry)
    }

    /// Builds the lyrics from one structured document of `getLyricsBySongId`.
    ///
    /// - Parameter entry: The document.
    /// - Returns: The lyrics.
    private static func lyrics(from entry: StructuredLyricsRow) -> Lyrics {
        let offset = TimeInterval(entry.offset ?? 0) / 1000
        let rows = entry.line ?? []
        if entry.synced == true {
            let lines = rows.enumerated().map { index, row in
                let start = TimeInterval(row.start ?? 0) / 1000 - offset
                let text = (row.value ?? "").trimmingCharacters(in: .whitespaces)
                return LyricsLine(id: index, text: text, start: max(0, start), opensVerse: false)
            }
            return Lyrics(isSynced: true, lines: lines)
        }
        var lines: [LyricsLine] = []
        var opensVerse = false
        for row in rows {
            let text = (row.value ?? "").trimmingCharacters(in: .whitespaces)
            if text.isEmpty {
                opensVerse = true
                continue
            }
            lines.append(LyricsLine(id: lines.count, text: text, start: nil, opensVerse: opensVerse))
            opensVerse = false
        }
        return Lyrics(isSynced: false, lines: lines)
    }

    /// Reads the server's availability for the given ids.
    ///
    /// - Parameter ids: Track or album client ids.
    /// - Returns: One entry per known id; empty when the answer has no list.
    package func availability(ids: [String]) async throws -> [AvailabilityEntry] {
        guard !ids.isEmpty else { return [] }
        let params = ids.map { ("id", $0) }
        let body = try await send(connection.rest("hsGetAvailability", params))
        guard let rows = body.availabilities?.availability else { return [] }
        return rows.map { row in
            AvailabilityEntry(
                id: row.id ?? "",
                state: Availability(rawValue: row.state ?? ""),
                inLibrary: row.inLibrary ?? false,
                acquisitionID: row.acquisitionId,
                percent: row.percent,
                fastStart: row.fastStart ?? false,
                progressive: row.progressive ?? false,
                awaitingSource: row.awaitingSource ?? false,
                parkReason: row.parkReason.map { ParkReason(rawValue: $0) }
            )
        }
    }

    /// Asks the server to acquire a track.
    ///
    /// - Parameters:
    ///   - id: The track's client id.
    ///   - priority: The acquisition priority.
    ///   - retry: Whether to ignore the track's cooldown.
    /// - Returns: The row for the id, else the first row, or nil when there is none.
    package func acquire(
        id: String,
        priority: AcquisitionPriority,
        retry: Bool
    ) async throws -> Acquisition? {
        var params: [(String, String)] = [
            ("id", id),
            ("priority", priority.rawValue),
        ]
        if retry {
            params.append(("retry", "1"))
        }
        let body = try await send(connection.rest("hsAcquire", params))
        guard let rows = body.acquisitions?.acquisition, let first = rows.first else {
            return nil
        }
        let chosen = rows.first { $0.targetId == id } ?? first
        return chosen.acquisition
    }

    /// Asks the server to acquire several tracks at once.
    ///
    /// - Parameters:
    ///   - ids: The tracks' client ids, sent as repeated `id` parameters.
    ///   - priority: The acquisition priority.
    ///   - retry: Whether the request ignores each track's cooldown after a failure.
    /// - Returns: The row for every id the server answered, in its order.
    /// - Throws: `HSError` when the request fails; `.forbidden(reason: "quota-exceeded")` when
    ///   the caller's daily allowance is used up and `.forbidden(reason: "permission-denied")`
    ///   when the account may not acquire.
    package func acquire(
        ids: [String],
        priority: AcquisitionPriority,
        retry: Bool = false
    ) async throws -> [Acquisition] {
        guard !ids.isEmpty else { return [] }
        var params: [(String, String)] = ids.map { ("id", $0) }
        params.append(("priority", priority.rawValue))
        if retry {
            params.append(("retry", "1"))
        }
        let body = try await send(connection.rest("hsAcquire", params))
        return (body.acquisitions?.acquisition ?? []).map(\.acquisition)
    }

    /// Tells the server to stop acquiring a song that is no longer wanted.
    ///
    /// - Parameter id: The acquisition's client id (`ac_...`).
    /// - Throws: `HSError` when the request fails.
    package func abandonAcquisition(id: String) async throws {
        _ = try await send(connection.rest("hsAbandonAcquisition", [("id", id)]))
    }

    /// Lists the acquisitions that still hold work, newest first.
    ///
    /// The server answers the caller's own acquisitions, or every account's for an administrator.
    ///
    /// - Parameters:
    ///   - count: How many rows to ask for, at most 500.
    ///   - offset: How many of the newest rows to skip, for the next page.
    /// - Returns: The acquisitions in the server's order.
    /// - Throws: `HSError` when the request fails.
    package func acquisitions(count: Int, offset: Int = 0) async throws -> [Acquisition] {
        let body = try await send(connection.rest("hsGetAcquisitions", [
            ("state", "active"),
            ("count", String(max(0, count))),
            ("offset", String(max(0, offset))),
        ]))
        return (body.acquisitions?.acquisition ?? []).map(\.acquisition)
    }

    /// Cancels one acquisition, so the server stops fetching it.
    ///
    /// Cancelling one that already ended succeeds.
    ///
    /// - Parameter id: The acquisition's client id (`ac_...`).
    /// - Throws: `HSError` when the request fails; `.forbidden` when the account may not cancel this one.
    package func cancelAcquisition(id: String) async throws {
        _ = try await send(connection.rest("hsCancelAcquisition", [("id", id)]))
    }

    /// Reads what the server can do.
    package func serverInfo() async throws -> ServerCapabilities {
        let body = try await send(connection.rest("hsGetServerInfo", []))
        guard let info = body.serverInfo else {
            throw HSError.decoding
        }
        let layers = (info.layers?.layer ?? []).map { layer in
            ServerCapabilities.Layer(
                name: layer.name ?? "",
                instances: layer.instances?.instance ?? []
            )
        }
        return ServerCapabilities(
            pendingMode: info.pendingMode,
            catalogEnabled: info.catalogEnabled ?? false,
            acquisitionEnabled: info.acquisitionEnabled ?? false,
            layers: layers,
            features: info.features ?? []
        )
    }

    /// Lists the playlists the caller may see.
    ///
    /// - Returns: The playlists in the server's order.
    /// - Throws: `HSError` when the request fails.
    package func playlists() async throws -> [Playlist] {
        let body = try await send(connection.rest("getPlaylists", []))
        let rows = body.playlists?.playlist ?? []
        return rows.compactMap(Self.playlist(from:))
    }

    /// Maps a playlist row to the playlist model.
    ///
    /// - Parameter row: The REST row.
    /// - Returns: The playlist, or nil without an id.
    private static func playlist(from row: PlaylistRow) -> Playlist? {
        guard let id = row.id else { return nil }
        return Playlist(
            id: id,
            name: row.name ?? "",
            songCount: row.songCount ?? 0,
            duration: row.duration ?? 0,
            changed: row.changed ?? "",
            covers: row.hearthsound?.covers ?? [],
            generatedBy: row.hearthsound?.generatedBy,
            expiresAt: row.hearthsound?.expiresAt.map {
                Date(timeIntervalSince1970: Double($0) / 1000)
            },
            owner: row.owner ?? "",
            isPublic: row.public ?? false,
            isTemporary: row.hearthsound?.temporary ?? false
        )
    }

    /// Creates a playlist, optionally holding the given songs.
    ///
    /// - Parameters:
    ///   - name: The playlist name, as typed.
    ///   - songIDs: The songs the new playlist starts with.
    /// - Returns: The created playlist.
    /// - Throws: `HSError` when the request fails.
    package func createPlaylist(name: String, songIDs: [String] = []) async throws -> Playlist {
        var params: [(String, String)] = [("name", name)]
        for songID in songIDs {
            params.append(("songId", songID))
        }
        let body = try await send(connection.rest("createPlaylist", params))
        guard let row = body.playlist, let playlist = Self.playlist(from: row) else {
            throw HSError.decoding
        }
        return playlist
    }

    /// Changes a playlist in one request: its name, its sharing, songs added
    /// and songs removed.
    ///
    /// - Parameters:
    ///   - id: The playlist's client id.
    ///   - name: The new name, when it changes.
    ///   - isPublic: The new sharing state, when it changes.
    ///   - adding: Song ids to append, in order.
    ///   - removing: Zero-based positions in the current playlist to remove.
    /// - Throws: `HSError` when the request fails.
    package func updatePlaylist(
        id: String,
        name: String? = nil,
        isPublic: Bool? = nil,
        adding: [String] = [],
        removing: [Int] = []
    ) async throws {
        var params: [(String, String)] = [("playlistId", id)]
        if let name {
            params.append(("name", name))
        }
        if let isPublic {
            params.append(("public", isPublic ? "true" : "false"))
        }
        for songID in adding {
            params.append(("songIdToAdd", songID))
        }
        for index in removing {
            params.append(("songIndexToRemove", String(index)))
        }
        _ = try await send(connection.rest("updatePlaylist", params))
    }

    /// Deletes a playlist.
    ///
    /// - Parameter id: The playlist's client id.
    /// - Throws: `HSError` when the request fails.
    package func deletePlaylist(id: String) async throws {
        _ = try await send(connection.rest("deletePlaylist", [("id", id)]))
    }

    /// Keeps the playlist alive: a generated playlist still refreshes, but no longer expires.
    ///
    /// - Parameter id: The playlist's client id.
    /// - Throws: `HSError` when the request fails.
    package func keepPlaylist(id: String) async throws {
        _ = try await send(connection.rest("hsSetPlaylistLifetime", [("playlistId", id), ("temporary", "false")]))
    }

    /// Reads one page of albums in a chosen order.
    ///
    /// - Parameters:
    ///   - order: The sort order or genre the list is in.
    ///   - offset: How many albums to skip.
    ///   - count: The page size, at most 500.
    /// - Returns: The albums on the page, how many rows the server sent, and
    ///   each album's creation date.
    /// - Throws: `HSError` when the request fails.
    package func albums(
        _ order: AlbumOrder = .sorted(.name),
        offset: Int = 0,
        count: Int = 500
    ) async throws -> AlbumPage {
        var params: [(String, String)] = []
        switch order {
        case .genre(let name):
            params.append(("type", "byGenre"))
            params.append(("genre", name))
        case .sorted(let sort):
            params.append(("type", Self.albumListType(sort)))
            if sort == .year {
                params.append(("fromYear", "9999"))
                params.append(("toYear", "1"))
            }
        }
        params.append(("size", String(count)))
        params.append(("offset", String(offset)))
        params.append(("musicFolderId", "1"))
        let body = try await send(connection.rest("getAlbumList2", params))
        let rows = body.albumList2?.album ?? []
        let albums = rows.compactMap(Self.album(from:))
        var created: [String: Date] = [:]
        for row in rows {
            if let id = row.id, let date = Self.date(from: row.created) {
                created[id] = date
            }
        }
        return AlbumPage(
            albums: albums,
            rowCount: rows.count,
            created: created,
            statuses: Self.statuses(from: rows)
        )
    }

    /// Lists the artists the caller may see.
    ///
    /// - Parameter sort: The order to list the artists in.
    /// - Returns: The artists in the server's order, each with its index group,
    ///   and each artist's opinion and library membership by id.
    /// - Throws: `HSError` when the request fails.
    package func artists(sort: ArtistSort = .name) async throws -> ArtistList {
        var params: [(String, String)] = [("musicFolderId", "1")]
        if sort != .name {
            params.append(("sort", sort.rawValue))
        }
        let body = try await send(connection.rest("getArtists", params))
        var artists: [Artist] = []
        var statuses: [String: EntityStatus] = [:]
        for index in body.artists?.index ?? [] {
            let title = index.name ?? "#"
            for row in index.artist ?? [] {
                guard let id = row.id else { continue }
                artists.append(Artist(
                    id: id,
                    name: row.name ?? "",
                    indexTitle: title,
                    inLibrary: row.hearthsound?.inLibrary ?? true
                ))
                statuses[id] = Self.status(from: row)
            }
        }
        return ArtistList(artists: artists, statuses: statuses)
    }

    /// Lists the genres of the library and their counts.
    ///
    /// - Returns: The genres in the server's order.
    /// - Throws: `HSError` when the request fails.
    package func genres() async throws -> [Genre] {
        let body = try await send(connection.rest("getGenres", [("musicFolderId", "1")]))
        return (body.genres?.genre ?? []).compactMap { row in
            guard let name = row.value, !name.isEmpty else { return nil }
            return Genre(
                name: name,
                songCount: row.songCount ?? 0,
                albumCount: row.albumCount ?? 0
            )
        }
    }

    /// Lists the caller's liked albums and artists.
    ///
    /// - Returns: The liked albums and liked artists, in the server's order,
    ///   and each one's opinion and library membership by id.
    /// - Throws: `HSError` when the request fails.
    package func starred() async throws -> (
        albums: [Album],
        artists: [Artist],
        statuses: [String: EntityStatus]
    ) {
        let body = try await send(connection.rest("getStarred2", [("musicFolderId", "1")]))
        let albumRows = body.starred2?.album ?? []
        let artistRows = body.starred2?.artist ?? []
        let albums = albumRows.compactMap(Self.album(from:))
        let artists = artistRows.compactMap { row -> Artist? in
            guard let id = row.id else { return nil }
            return Artist(
                id: id,
                name: row.name ?? "",
                indexTitle: "#",
                inLibrary: row.hearthsound?.inLibrary ?? true
            )
        }
        var statuses = Self.statuses(from: albumRows)
        for row in artistRows {
            guard let id = row.id else { continue }
            statuses[id] = Self.status(from: row)
        }
        return (albums, artists, statuses)
    }

    /// Draws random songs from the personal library.
    ///
    /// - Parameter count: How many songs to draw, at most 500.
    /// - Returns: The drawn songs, in the server's order.
    /// - Throws: `HSError` when the request fails.
    package func randomSongs(count: Int) async throws -> [Song] {
        let body = try await send(connection.rest("getRandomSongs", [
            ("size", String(count)),
            ("musicFolderId", "1"),
        ]))
        return (body.randomSongs?.song ?? []).compactMap(Self.song(from:))
    }

    /// Lists the albums a listening service recommends.
    ///
    /// - Parameter count: How many albums, 1 through 100.
    /// - Returns: The recommended albums, and each one's opinion and library
    ///   membership by id.
    /// - Throws: `HSError` when the request fails.
    package func recommendedAlbums(
        count: Int
    ) async throws -> (albums: [Album], statuses: [String: EntityStatus]) {
        let body = try await send(connection.rest("hsGetRecommendedAlbums", [
            ("size", String(count)),
        ]))
        let rows = body.recommendedAlbums?.album ?? []
        return (rows.compactMap(Self.album(from:)), Self.statuses(from: rows))
    }

    /// Lists albums by artists similar to the caller's most recent play.
    ///
    /// - Parameter count: How many albums, 1 through 100.
    /// - Returns: The albums, the seed artist's name, when one is named, and
    ///   each album's opinion and library membership by id.
    /// - Throws: `HSError` when the request fails.
    package func similarArtistAlbums(
        count: Int
    ) async throws -> (albums: [Album], seedName: String?, statuses: [String: EntityStatus]) {
        let body = try await send(connection.rest("hsGetSimilarArtistAlbums", [
            ("size", String(count)),
        ]))
        let rows = body.similarArtistAlbums?.album ?? []
        let name = body.similarArtistAlbums?.seedArtist?.name
        return (
            rows.compactMap(Self.album(from:)),
            name.flatMap { $0.isEmpty ? nil : $0 },
            Self.statuses(from: rows)
        )
    }

    /// Records the caller's like, dislike or lack of opinion of an entity.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - value: The opinion to record.
    /// - Throws: `HSError` when the request fails or the server refuses the id.
    package func setFeedback(id: String, value: FeedbackValue) async throws {
        let body = try await send(connection.rest("hsSetFeedback", [
            ("id", id),
            ("value", value.rawValue),
        ]))
        try Self.checkBulkResult(body, id: id)
    }

    /// Adds an entity to the caller's library or removes it.
    ///
    /// - Parameters:
    ///   - inLibrary: Whether the library should hold the entity.
    ///   - id: The entity's client id.
    /// - Throws: `HSError` when the request fails or the server refuses the id.
    package func setInLibrary(_ inLibrary: Bool, id: String) async throws {
        let body = try await send(connection.rest(inLibrary ? "hsSave" : "hsUnsave", [
            ("id", id),
        ]))
        try Self.checkBulkResult(body, id: id)
    }

    /// Records the caller's rating of an entity.
    ///
    /// - Parameters:
    ///   - rating: The rating from 0 to 5; 0 clears it.
    ///   - id: The entity's client id.
    /// - Throws: `HSError` when the request fails.
    package func setRating(_ rating: Int, id: String) async throws {
        _ = try await send(connection.rest("setRating", [
            ("id", id),
            ("rating", String(rating)),
        ]))
    }

    /// The server's `getAlbumList2` type for one album sort.
    private static func albumListType(_ sort: AlbumSort) -> String {
        switch sort {
        case .name: return "alphabeticalByName"
        case .artist: return "alphabeticalByArtist"
        case .newest: return "newest"
        case .recent: return "recent"
        case .frequent: return "frequent"
        case .highest: return "highest"
        case .starred: return "starred"
        case .year: return "byYear"
        case .random: return "random"
        }
    }

    /// Maps one album row of any REST listing to the album model.
    private static func album(from row: AlbumRow) -> Album? {
        guard let id = row.id else { return nil }
        let edition = row.version.flatMap { $0.isEmpty ? nil : $0 }
        let year = row.year.flatMap { $0 > 0 ? $0 : nil }
        let artists = row.artists?.compactMap(\.id) ?? []
        return Album(
            id: id,
            title: row.name ?? "",
            artistLine: row.displayArtist ?? row.artist ?? "",
            edition: edition,
            year: year,
            sortName: row.sortName,
            artistIDs: artists,
            inLibrary: row.hearthsound?.inLibrary ?? true,
            albumType: nil
        )
    }

    /// Parses an RFC 3339 timestamp with, then without, fractional seconds.
    private static func date(from text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) {
            return date
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(text)
    }

    /// Maps one album row's opinion and library membership.
    private static func status(from row: AlbumRow) -> EntityStatus {
        status(starred: row.starred, userRating: row.userRating, hearthsound: row.hearthsound)
    }

    /// Maps the opinion and library membership of every album row with an id.
    private static func statuses(from rows: [AlbumRow]) -> [String: EntityStatus] {
        var statuses: [String: EntityStatus] = [:]
        for row in rows {
            guard let id = row.id else { continue }
            statuses[id] = status(from: row)
        }
        return statuses
    }

    /// Maps one artist row's opinion and library membership.
    private static func status(from row: ArtistRow) -> EntityStatus {
        status(starred: row.starred, userRating: row.userRating, hearthsound: row.hearthsound)
    }

    /// Builds the opinion and library membership an album or artist row carries.
    ///
    /// A non-empty `starred` timestamp is a like, as in `song(from:)`, and a
    /// missing vendor member leaves library membership unknown.
    ///
    /// - Parameters:
    ///   - starred: The time the row was liked, when it is liked.
    ///   - userRating: The caller's rating, from 0 to 5.
    ///   - hearthsound: The vendor member holding the dislike and library flags.
    /// - Returns: The entity's status.
    private static func status(
        starred: String?,
        userRating: Int?,
        hearthsound: VendorMember?
    ) -> EntityStatus {
        EntityStatus(
            feedback: Feedback(
                isLiked: !(starred ?? "").isEmpty,
                isDisliked: hearthsound?.disliked ?? false,
                rating: userRating ?? 0
            ),
            inLibrary: hearthsound?.inLibrary
        )
    }

    /// Maps one song row of a REST listing or `getSong` to the song and its stored file.
    ///
    /// - Parameter row: The song row.
    /// - Returns: The lookup, or nil when the row has no id.
    private static func lookup(from row: ChildRow) -> SongLookup? {
        guard let song = song(from: row) else { return nil }
        let contentType = row.contentType ?? ""
        guard !contentType.isEmpty else { return SongLookup(song: song, file: nil) }
        let quality = row.hearthsound?.quality.map { item in
            Quality(
                format: item.format,
                bitrateKbps: item.bitrateKbps,
                sampleRate: item.sampleRate,
                bitDepth: item.bitDepth,
                lossless: item.lossless
            )
        }
        let file = StoredFile(
            contentType: contentType,
            suffix: row.suffix ?? "",
            size: row.size ?? 0,
            duration: TimeInterval(row.duration ?? 0),
            quality: quality,
            channels: row.channelCount
        )
        return SongLookup(song: song, file: file)
    }

    /// Maps one song row of any REST listing to the song model.
    private static func song(from row: ChildRow) -> Song? {
        guard let id = row.id else { return nil }
        var artists: [ArtistCredit] = (row.artists ?? []).compactMap { credit in
            guard let name = credit.name, !name.isEmpty else { return nil }
            return ArtistCredit(id: credit.id ?? "", name: name)
        }
        if artists.isEmpty, let name = row.artist, !name.isEmpty {
            artists = [ArtistCredit(id: row.artistId ?? "", name: name)]
        }
        let vendor = row.hearthsound
        let availability: Availability
        if let state = vendor?.availability, !state.isEmpty {
            availability = Availability(rawValue: state)
        } else if row.contentType?.isEmpty == false {
            availability = .local
        } else {
            availability = .remote
        }
        let hasStar = !(row.starred ?? "").isEmpty
        return Song(
            id: id,
            title: row.title ?? "",
            artists: artists,
            albumID: row.albumId.flatMap { $0.isEmpty ? nil : $0 },
            albumTitle: row.album.flatMap { $0.isEmpty ? nil : $0 },
            duration: row.duration.map { TimeInterval($0) },
            availability: availability,
            inLibrary: vendor?.inLibrary ?? true,
            isExplicit: row.explicitStatus == "explicit",
            hasImage: true,
            feedback: Feedback(
                isLiked: hasStar,
                isDisliked: vendor?.disliked ?? false,
                rating: row.userRating ?? 0
            )
        )
    }

    /// Throws when a bulk write's answer reports the id as failed.
    private static func checkBulkResult(_ body: SubsonicBody, id: String) throws {
        if let failure = body.bulkResult?.failed?.first(where: { $0.id == id }) {
            throw HSError.invalid(detail: failure.reason)
        }
    }

    /// Reports that a song started or that a play should be recorded.
    ///
    /// - Parameters:
    ///   - id: The song's client id.
    ///   - submission: Whether the play is complete enough for the server to record it.
    ///   - at: When the song started playing.
    /// - Throws: `HSError` when the request fails.
    package func scrobble(id: String, submission: Bool, at: Date) async throws {
        let milliseconds = Int64((at.timeIntervalSince1970 * 1000).rounded())
        _ = try await send(connection.rest("scrobble", [
            ("id", id),
            ("submission", submission ? "true" : "false"),
            ("time", String(milliseconds)),
        ]))
    }

    /// Reports what the player is doing with a song.
    ///
    /// - Parameters:
    ///   - id: The song's client id.
    ///   - state: The playback state.
    ///   - position: How far into the song playback is, in seconds.
    ///   - ignoresScrobble: Whether the server must not record a play from this report.
    /// - Throws: `HSError` when the request fails.
    package func reportPlayback(
        id: String,
        state: PlaybackReportState,
        position: TimeInterval,
        ignoresScrobble: Bool
    ) async throws {
        let milliseconds = max(0, Int64((position * 1000).rounded()))
        _ = try await send(connection.rest("reportPlayback", [
            ("mediaId", id),
            ("mediaType", "song"),
            ("positionMs", String(milliseconds)),
            ("state", state.rawValue),
            ("ignoreScrobble", ignoresScrobble ? "true" : "false"),
        ]))
    }

    /// Tells the server which songs play now and follow, for its prefetch scheduler.
    ///
    /// - Parameters:
    ///   - current: The playing song's client id.
    ///   - next: The client ids of the songs that follow, in order.
    /// - Throws: `HSError` when the request fails.
    package func setQueue(current: String, next: [String]) async throws {
        var params: [(String, String)] = [
            ("current", current),
            ("client", connection.clientName),
        ]
        for id in next {
            params.append(("next", id))
        }
        _ = try await send(connection.rest("hsSetQueue", params))
    }

    /// Builds a GET request for a media stream in the requested delivery.
    ///
    /// The `stream` endpoint keeps the file's channels. A transcode limited to
    /// stereo uses `getTranscodeStream`, which accepts whole seconds only.
    ///
    /// - Parameters:
    ///   - id: The track's client id.
    ///   - delivery: The requested form of the stream.
    ///   - offset: The start offset in seconds; used by `transcode` only.
    ///   - limitsToStereo: Whether the server mixes a transcode down to two channels.
    /// - Returns: The media request.
    package func streamRequest(
        id: String,
        delivery: Delivery,
        offset: TimeInterval = 0,
        limitsToStereo: Bool = false
    ) -> URLRequest {
        if delivery == .transcode, limitsToStereo {
            return connection.media("getTranscodeStream", [
                ("mediaId", id),
                ("mediaType", "song"),
                ("transcodeParams", "opus-256-2"),
                ("offset", String(Int(max(0, offset)))),
            ])
        }
        var params: [(String, String)] = [("id", id)]
        switch delivery {
        case .raw:
            params.append(("format", "raw"))
        case .transcode:
            params.append(("format", "opus"))
            params.append(("maxBitRate", "256"))
            let start = max(0, offset)
            if start > 0 {
                params.append(("timeOffset", Self.offsetString(start)))
            }
        case .growing:
            params.append(("format", "opus"))
            params.append(("maxBitRate", "256"))
            params.append(("hsHandoff", "client"))
        }
        return connection.media("stream", params)
    }

    /// Maps a failed media or REST HTTP response to an `HSError`.
    ///
    /// A problem document gives the reason or detail; a failed Subsonic
    /// envelope gives its `hearthsoundReason` or message.
    ///
    /// - Parameters:
    ///   - status: The HTTP status code.
    ///   - body: The response body, when available.
    ///   - retryAfter: The `Retry-After` header in seconds, when present.
    /// - Returns: The matching `HSError`.
    package static func failure(
        status: Int,
        body: Data = Data(),
        retryAfter: TimeInterval? = nil
    ) -> HSError {
        let problem = try? JSONDecoder().decode(ProblemFailureBody.self, from: body)
        let envelope = try? JSONDecoder().decode(FailureEnvelope.self, from: body)
        let subsonic = envelope?.response.error
        let reason = problem?.code ?? subsonic?.hearthsoundReason
        let detail = problem?.detail ?? subsonic?.message
        switch status {
        case 401:
            return .unauthorized
        case 403:
            return .forbidden(reason: reason)
        case 404:
            return .notFound
        case 409:
            return .conflict(detail: detail)
        case 429:
            return .rateLimited(after: retryAfter)
        case 503:
            return .unavailable(after: retryAfter)
        case 400, 413, 415, 422:
            return .invalid(detail: detail)
        default:
            return .server(status: status)
        }
    }

    /// Maps a failed media HTTP response, reading `Retry-After` from its headers.
    ///
    /// - Parameters:
    ///   - response: The failed response.
    ///   - body: The response body, when available.
    /// - Returns: The matching `HSError`.
    package static func failure(for response: HTTPURLResponse, body: Data = Data()) -> HSError {
        failure(
            status: response.statusCode,
            body: body,
            retryAfter: HTTPHeaderLookup.retryAfter(in: response)
        )
    }

    /// Sends a REST request, checks its HTTP status and unwraps the envelope.
    private func send(_ request: URLRequest) async throws -> SubsonicBody {
        let (data, response) = try await http.data(for: request)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.failure(for: response, body: data)
        }
        return try Self.decodeBody(data)
    }

    /// Decodes a Subsonic envelope and throws its failure, when it failed.
    private static func decodeBody(_ data: Data) throws -> SubsonicBody {
        let envelope: SubsonicEnvelope
        do {
            envelope = try JSONDecoder().decode(SubsonicEnvelope.self, from: data)
        } catch {
            throw HSError.decoding
        }
        let body = envelope.response
        if body.status?.lowercased() == "failed" || (body.status == nil && body.error != nil) {
            throw envelopeFailure(body.error)
        }
        return body
    }

    /// Maps a failed Subsonic envelope to an `HSError`.
    private static func envelopeFailure(_ error: SubsonicErrorBody?) -> HSError {
        guard let error else { return .server(status: 0) }
        let code = error.code ?? 0
        switch code {
        case 40...44:
            return .unauthorized
        case 50:
            return .forbidden(reason: error.hearthsoundReason)
        case 70:
            return .notFound
        case 10:
            return .invalid(detail: error.message)
        default:
            return .server(status: code)
        }
    }

    /// Formats an offset in seconds with three decimals.
    private static func offsetString(_ offset: TimeInterval) -> String {
        let milliseconds = Int((offset * 1000).rounded())
        let seconds = milliseconds / 1000
        let fraction = milliseconds % 1000
        return "\(seconds)." + String(format: "%03d", fraction)
    }
}

/// The outcome of an unauthenticated identification request.
package struct IdentifyOutcome: Sendable, Equatable {
    /// The server type from the envelope.
    package let type: String?
    /// The server version from the envelope.
    package let version: String?
    /// The resolved redirect location of a 3xx answer, when present.
    package let redirect: URL?

    /// Creates an identification outcome.
    package init(type: String?, version: String?, redirect: URL?) {
        self.type = type
        self.version = version
        self.redirect = redirect
    }
}

/// The top-level Subsonic envelope.
private struct SubsonicEnvelope: Decodable {
    let response: SubsonicBody

    enum CodingKeys: String, CodingKey {
        case response = "subsonic-response"
    }
}

/// The members of `subsonic-response` used by this client.
private struct SubsonicBody: Decodable {
    let status: String?
    let type: String?
    let serverVersion: String?
    let error: SubsonicErrorBody?
    let song: ChildRow?
    let playQueueByIndex: PlayQueueByIndex?
    let lyricsList: LyricsContainer?
    let availabilities: AvailabilityContainer?
    let acquisitions: AcquisitionContainer?
    let serverInfo: ServerInfoPayload?
    let playlists: PlaylistsContainer?
    let playlist: PlaylistRow?
    let album: AlbumWithSongsRow?
    let albumList2: AlbumListContainer?
    let artists: ArtistsContainer?
    let genres: GenresContainer?
    let starred2: Starred2Container?
    let randomSongs: RandomSongsContainer?
    let recommendedAlbums: RecommendedAlbumsContainer?
    let similarArtistAlbums: SimilarArtistAlbumsContainer?
    let bulkResult: BulkResultBody?
}

/// The `playQueueByIndex` member of a saved-queue answer.
private struct PlayQueueByIndex: Decodable {
    let currentIndex: Int?
    let position: Int64?
    let entry: [ChildRow]?
    let changedBy: String?
}

/// The `error` member of a failed envelope.
private struct SubsonicErrorBody: Decodable {
    let code: Int?
    let message: String?
    let hearthsoundReason: String?
}

/// The `quality` member of a song's vendor member.
private struct SubsonicQuality: Decodable {
    let format: String?
    let bitrateKbps: Int?
    let sampleRate: Int?
    let bitDepth: Int?
    let lossless: Bool?
}

/// The `lyricsList` member of `getLyricsBySongId`.
private struct LyricsContainer: Decodable {
    let structuredLyrics: [StructuredLyricsRow]?
}

/// One structured lyrics document of `getLyricsBySongId`.
private struct StructuredLyricsRow: Decodable {
    let synced: Bool?
    let offset: Int?
    let line: [LyricsLineRow]?
}

/// One line of a structured lyrics document.
private struct LyricsLineRow: Decodable {
    let start: Int?
    let value: String?
}

/// The `availabilities` member of `hsGetAvailability`.
private struct AvailabilityContainer: Decodable {
    let availability: [AvailabilityRow]?
}

/// One entry of the availability list.
private struct AvailabilityRow: Decodable {
    let id: String?
    let state: String?
    let inLibrary: Bool?
    let acquisitionId: String?
    let percent: Int?
    let fastStart: Bool?
    let progressive: Bool?
    let awaitingSource: Bool?
    let parkReason: String?
}

/// The `acquisitions` member of `hsAcquire`.
private struct AcquisitionContainer: Decodable {
    let acquisition: [AcquisitionRow]?
}

/// One row of the acquisition list.
private struct AcquisitionRow: Decodable {
    let id: String?
    let targetId: String?
    let state: String?
    let percent: Int?
    let awaitingSource: Bool?
    let parkReason: String?
    let fastStart: Bool?
    let progressive: Bool?
    let failureReason: String?
    let failureDetail: String?

    /// The mapped acquisition.
    var acquisition: Acquisition {
        Acquisition(
            id: id ?? "",
            targetID: targetId ?? "",
            state: AcquisitionState(rawValue: state ?? ""),
            percent: percent,
            awaitingSource: awaitingSource ?? false,
            parkReason: parkReason.map { ParkReason(rawValue: $0) },
            fastStart: fastStart ?? false,
            progressive: progressive ?? false,
            failureReason: failureReason.map { FailureReason(rawValue: $0) },
            failureDetail: failureDetail
        )
    }
}

/// The vendor `hearthsound` member of a track, album or artist row.
private struct VendorMember: Decodable {
    let availability: String?
    let inLibrary: Bool?
    let disliked: Bool?
    let quality: SubsonicQuality?
}

/// The `playlists` member of `getPlaylists`.
private struct PlaylistsContainer: Decodable {
    let playlist: [PlaylistRow]?
}

/// One row of `getPlaylists`.
private struct PlaylistRow: Decodable {
    let id: String?
    let name: String?
    let songCount: Int?
    let duration: Double?
    let changed: String?
    let owner: String?
    let `public`: Bool?
    let hearthsound: PlaylistVendorRow?
    let entry: [ChildRow]?
}

/// The `album` member of `getAlbum`.
private struct AlbumWithSongsRow: Decodable {
    let id: String?
    let song: [ChildRow]?
}

/// The vendor `hearthsound` member of a playlist row.
private struct PlaylistVendorRow: Decodable {
    let covers: [String]?
    let generatedBy: String?
    let expiresAt: Int64?
    let temporary: Bool?
}

/// The `albumList2` member of `getAlbumList2`.
private struct AlbumListContainer: Decodable {
    let album: [AlbumRow]?
}

/// One album row of any REST listing.
private struct AlbumRow: Decodable {
    let id: String?
    let name: String?
    let artist: String?
    let displayArtist: String?
    let version: String?
    let year: Int?
    let sortName: String?
    let artists: [AlbumArtistRow]?
    let created: String?
    let starred: String?
    let userRating: Int?
    let hearthsound: VendorMember?
}

/// One credited artist of an album row.
private struct AlbumArtistRow: Decodable {
    let id: String?
}

/// The `artists` member of `getArtists`.
private struct ArtistsContainer: Decodable {
    let index: [ArtistIndexRow]?
}

/// One index group of `getArtists`.
private struct ArtistIndexRow: Decodable {
    let name: String?
    let artist: [ArtistRow]?
}

/// One artist row of `getArtists` or `getStarred2`.
private struct ArtistRow: Decodable {
    let id: String?
    let name: String?
    let starred: String?
    let userRating: Int?
    let hearthsound: VendorMember?
}

/// The `genres` member of `getGenres`.
private struct GenresContainer: Decodable {
    let genre: [GenreRow]?
}

/// One row of `getGenres`.
private struct GenreRow: Decodable {
    let value: String?
    let songCount: Int?
    let albumCount: Int?
}

/// The `starred2` member of `getStarred2`.
private struct Starred2Container: Decodable {
    let artist: [ArtistRow]?
    let album: [AlbumRow]?
    let song: [ChildRow]?
}

/// The `randomSongs` member of `getRandomSongs`.
private struct RandomSongsContainer: Decodable {
    let song: [ChildRow]?
}

/// One song row of a REST listing.
private struct ChildRow: Decodable {
    let id: String?
    let title: String?
    let artist: String?
    let artistId: String?
    let artists: [ArtistCreditRow]?
    let album: String?
    let albumId: String?
    let duration: Int?
    let contentType: String?
    let suffix: String?
    let size: Int64?
    let channelCount: Int?
    let explicitStatus: String?
    let starred: String?
    let userRating: Int?
    let hearthsound: VendorMember?
}

/// One credited artist of a song row.
private struct ArtistCreditRow: Decodable {
    let id: String?
    let name: String?
}

/// The `recommendedAlbums` member of `hsGetRecommendedAlbums`.
private struct RecommendedAlbumsContainer: Decodable {
    let album: [AlbumRow]?
}

/// The `similarArtistAlbums` member of `hsGetSimilarArtistAlbums`.
private struct SimilarArtistAlbumsContainer: Decodable {
    let album: [AlbumRow]?
    let seedArtist: SeedArtistRow?
}

/// The `seedArtist` member of `hsGetSimilarArtistAlbums`.
private struct SeedArtistRow: Decodable {
    let name: String?
}

/// The `bulkResult` member of `hsSetFeedback`, `hsSave` and `hsUnsave`.
private struct BulkResultBody: Decodable {
    let applied: [String]?
    let failed: [BulkFailureRow]?
}

/// One id a bulk write refused.
private struct BulkFailureRow: Decodable {
    let id: String?
    let reason: String?
}

/// The `serverInfo` member of `hsGetServerInfo`.
private struct ServerInfoPayload: Decodable {
    let pendingMode: String?
    let catalogEnabled: Bool?
    let acquisitionEnabled: Bool?
    let layers: LayersContainer?
    let features: [String]?
}

/// The `layers` member of `serverInfo`.
private struct LayersContainer: Decodable {
    let layer: [LayerPayload]?
}

/// One layer of `serverInfo.layers`.
private struct LayerPayload: Decodable {
    let name: String?
    let instances: InstancesContainer?
}

/// The `instances` member of a layer.
private struct InstancesContainer: Decodable {
    let instance: [String]?
}

/// A problem document used to enrich a failed HTTP status.
private struct ProblemFailureBody: Decodable {
    let code: String?
    let detail: String?
}

/// A failed Subsonic envelope used to enrich a failed HTTP status.
private struct FailureEnvelope: Decodable {
    let response: FailureEnvelopeBody

    enum CodingKeys: String, CodingKey {
        case response = "subsonic-response"
    }
}

/// The `subsonic-response` member holding only its error.
private struct FailureEnvelopeBody: Decodable {
    let error: SubsonicErrorBody?
}

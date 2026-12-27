// SPDX-License-Identifier: MPL-2.0
// NativeAPI: the generated client wrapped with bearer auth, model mapping and error mapping.
@diagnose(UnusedImportAccess, as: ignored)
package import Foundation
import HSModel
import HSTransport
@diagnose(UnusedImportAccess, as: ignored)
package import OpenAPIRuntime

/// Who is signed in, as the session endpoint reports it.
package struct SignedInUser: Sendable, Hashable {
    /// The account's client id (`us_...`).
    package let id: String
    /// The sign-in name.
    package let username: String
    /// The name clients show.
    package let displayName: String
    /// Whether the account administers the server.
    package let isAdmin: Bool
    /// Whether the account may trigger acquisitions.
    package let canAcquire: Bool
    /// Whether the account may download files.
    package let canDownload: Bool
    /// Whether the account may upload files.
    package let canUpload: Bool

    /// Creates a signed-in user.
    package init(
        id: String,
        username: String,
        displayName: String,
        isAdmin: Bool,
        canAcquire: Bool,
        canDownload: Bool,
        canUpload: Bool
    ) {
        self.id = id
        self.username = username
        self.displayName = displayName
        self.isAdmin = isAdmin
        self.canAcquire = canAcquire
        self.canDownload = canDownload
        self.canUpload = canUpload
    }
}

/// What the native system-info endpoint reports.
package struct ServerInfo: Sendable, Hashable {
    /// The server version.
    package let version: ServerVersion
    /// The native API version.
    package let apiVersion: Int
    /// Whether an acquisition instance is assigned to the acquisition layer.
    package let hasAcquisitionSource: Bool

    /// Creates a server-info description.
    package init(version: ServerVersion, apiVersion: Int, hasAcquisitionSource: Bool) {
        self.version = version
        self.apiVersion = apiVersion
        self.hasAcquisitionSource = hasAcquisitionSource
    }
}

/// The generated native API client plus the model and error mapping the app uses.
package struct NativeAPI: Sendable {
    private let client: Client
    private let connection: ServerConnection
    private let http: HTTPClient

    /// Creates a native API client for a server connection.
    ///
    /// - Parameters:
    ///   - connection: The server address, API key and client name.
    ///   - http: The HTTP client shared with the rest of the app.
    package init(connection: ServerConnection, http: HTTPClient) {
        self.connection = connection
        self.http = http
        let transport = NativeTransport(http: http)
        var middlewares: [any ClientMiddleware] = []
        if let apiKey = connection.apiKey, !apiKey.isEmpty {
            middlewares.append(BearerMiddleware(apiKey: apiKey))
        }
        self.client = Client(
            serverURL: connection.address,
            transport: transport,
            middlewares: middlewares
        )
    }

    /// Whether the server still needs its first administrator.
    package func setupRequired() async throws -> Bool {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.setupStatus(.init())
            }
            switch output {
            case .ok(let response):
                return try response.body.json.required
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode,
                    payload: payload,
                    retryAfter: context.retryAfter
                )
                throw error
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Reads the signed-in account.
    package func session() async throws -> SignedInUser {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.session(.init())
            }
            switch output {
            case .ok(let response):
                let body = try response.body.json
                return Self.user(from: body.user)
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode,
                    payload: payload,
                    retryAfter: context.retryAfter
                )
                throw error
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Reads the server's version, API version and acquisition availability.
    package func systemInfo() async throws -> ServerInfo {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.systemInfo(.init())
            }
            switch output {
            case .ok(let response):
                let info = try response.body.json
                guard let version = ServerVersion(info.version) else {
                    throw HSError.decoding
                }
                let hasAcquisitionSource = info.layers.contains { layer in
                    layer.layer == "acquisition" && !layer.instances.isEmpty
                }
                return ServerInfo(
                    version: version,
                    apiVersion: Int(info.apiVersion),
                    hasAcquisitionSource: hasAcquisitionSource
                )
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode,
                    payload: payload,
                    retryAfter: context.retryAfter
                )
                throw error
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Searches songs by text.
    ///
    /// - Parameters:
    ///   - text: The search text.
    ///   - limit: The most songs to return, clamped to 1 through 60.
    /// - Returns: The mapped songs and whether the catalog sources did not answer.
    package func searchSongs(
        _ text: String,
        limit: Int = 30
    ) async throws -> (songs: [Song], incomplete: Bool) {
        let bounded = max(1, min(limit, 60))
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.search(.init(query: .init(
                    q: text,
                    kinds: "tracks",
                    limit: Int32(bounded)
                )))
            }
            switch output {
            case .ok(let response):
                let view = try response.body.json
                return (view.tracks.map(Self.song(from:)), view.incomplete)
            case .badRequest(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 400,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode,
                    payload: payload,
                    retryAfter: context.retryAfter
                )
                throw error
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Revokes this device's API key.
    ///
    /// - Parameter id: The key's client id (`ak_...`).
    package func revokeKey(id: String) async throws {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.revokeApiKey(.init(path: .init(id: id)))
            }
            switch output {
            case .noContent:
                return
            case .notFound(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 404,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode,
                    payload: payload,
                    retryAfter: context.retryAfter
                )
                throw error
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Queues one collection and maps its items to songs.
    ///
    /// - Parameter collection: The collection to read.
    /// - Returns: The songs in the collection's own order.
    /// - Throws: `HSError` when the request fails.
    package func songs(in collection: SongCollection) async throws -> [Song] {
        switch collection {
        case .album(let id):
            return try await albumSongs(id: id)
        case .liked, .playlist, .artist:
            return try await queueSongs(source: collection.key)
        }
    }

    /// Reads one album's page and maps its tracks to songs.
    ///
    /// - Parameter id: The album's client id.
    /// - Returns: The album's tracks.
    /// - Throws: `HSError` when the request fails.
    private func albumSongs(id: String) async throws -> [Song] {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.albumPage(path: .init(id: id))
            }
            switch output {
            case .ok(let response):
                let page = try response.body.json
                return page.tracks.map(Self.song(from:))
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .notFound(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 404,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode,
                    payload: payload,
                    retryAfter: context.retryAfter
                )
                throw error
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Reads the queue of a collection and maps its items to songs.
    ///
    /// - Parameter source: The collection's key, such as `liked` or `playlist:<id>`.
    /// - Returns: The songs in the collection's own order.
    /// - Throws: `HSError` when the request fails.
    private func queueSongs(source: String) async throws -> [Song] {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.collectionQueue(query: .init(source: source))
            }
            switch output {
            case .ok(let response):
                let queue = try response.body.json
                return queue.items.map(Self.song(from:))
            case .badRequest(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 400,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .notFound(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 404,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode,
                    payload: payload,
                    retryAfter: context.retryAfter
                )
                throw error
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Reads the caller's recently played items, skipping stations.
    ///
    /// - Returns: The recent items, newest first.
    /// - Throws: `HSError` when the request fails.
    package func recentItems() async throws -> [RecentItem] {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.listRecent(query: .init(limit: 50))
            }
            switch output {
            case .ok(let response):
                let list = try response.body.json
                return list.items.compactMap(Self.recentItem(from:))
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode,
                    payload: payload,
                    retryAfter: context.retryAfter
                )
                throw error
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Records what the caller chose to play.
    ///
    /// - Parameter source: Where the pick came from.
    /// - Throws: `HSError` when the request fails.
    package func recordRecent(_ source: PlaySource) async throws {
        let kind: String
        let id: String
        switch source {
        case .playlist(let value):
            kind = "playlist"
            id = value
        case .album(let value):
            kind = "album"
            id = value
        case .artist(let value):
            kind = "artist"
            id = value
        case .track(let value):
            kind = "track"
            id = value
        }
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.recordRecent(body: .json(.init(id: id, kind: kind)))
            }
            switch output {
            case .noContent:
                return
            case .badRequest(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 400,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .notFound(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 404,
                    code: problem?.code,
                    detail: problem?.detail,
                    retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode,
                    payload: payload,
                    retryAfter: context.retryAfter
                )
                throw error
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Fetches the image of an entity at a requested size.
    ///
    /// The generated image operation returns no body, so this goes through
    /// `HTTPClient` directly. A missing image answers nil.
    ///
    /// - Parameters:
    ///   - id: The entity's client id.
    ///   - size: The requested size in pixels.
    /// - Returns: The image bytes, or nil when the server has no image.
    package func image(id: String, size: Int) async throws -> Data? {
        let request = connection.native(
            "/images/\(id)",
            query: [("size", String(size))]
        )
        let (data, response) = try await http.data(for: request)
        switch response.statusCode {
        case 200:
            return data
        case 404:
            return nil
        default:
            throw NativeProblemMapping.error(
                status: response.statusCode,
                body: data,
                retryAfter: HTTPHeaderLookup.retryAfter(in: response)
            )
        }
    }

    /// Maps a generated user to the signed-in user model.
    ///
    /// - Parameter user: The generated user view.
    /// - Returns: The mapped user.
    static func user(from user: Components.Schemas.UserView) -> SignedInUser {
        SignedInUser(
            id: user.id,
            username: user.username,
            displayName: user.displayName,
            isAdmin: user.isAdmin,
            canAcquire: user.permissions.acquire,
            canDownload: user.permissions.download,
            canUpload: user.permissions.upload
        )
    }

    /// Maps a queue item to the song model.
    ///
    /// - Parameter item: The generated queue item.
    /// - Returns: The mapped song, with the joined artist as one credit.
    static func song(from item: Components.Schemas.QueueItemView) -> Song {
        var artists: [ArtistCredit] = []
        if let name = item.artist, !name.isEmpty {
            artists = [ArtistCredit(id: item.artistId ?? "", name: name)]
        }
        return Song(
            id: item.id,
            title: item.title,
            artists: artists,
            albumID: item.albumId,
            albumTitle: item.album,
            duration: item.duration.map { TimeInterval($0) },
            availability: Availability(rawValue: item.availability),
            inLibrary: true,
            isExplicit: false,
            hasImage: true
        )
    }

    /// Maps a generated recent item to the recent model, skipping stations and
    /// unknown kinds.
    ///
    /// - Parameter item: The generated recent item.
    /// - Returns: The mapped recent item, or nil when it is not shown.
    static func recentItem(from item: Components.Schemas.RecentItemView) -> RecentItem? {
        let playedAt = Date(timeIntervalSince1970: Double(item.playedAt) / 1000)
        switch item.kind {
        case "album":
            guard let album = item.album else { return nil }
            return RecentItem(
                kind: .album,
                itemID: album.id,
                title: album.title,
                subtitle: album.displayArtist ?? "",
                playedAt: playedAt
            )
        case "artist":
            guard let artist = item.artist else { return nil }
            return RecentItem(
                kind: .artist,
                itemID: artist.id,
                title: artist.name,
                subtitle: "",
                playedAt: playedAt
            )
        case "playlist":
            guard let playlist = item.playlist else { return nil }
            return RecentItem(
                kind: .playlist,
                itemID: playlist.id,
                title: playlist.name,
                subtitle: "",
                playedAt: playedAt
            )
        default:
            return nil
        }
    }

    /// Maps a generated track summary to the song model.
    ///
    /// - Parameter track: The generated track summary.
    /// - Returns: The mapped song.
    static func song(from track: Components.Schemas.TrackSummary) -> Song {
        Song(
            id: track.id,
            title: track.title,
            artists: track.artists.map { ArtistCredit(id: $0.id, name: $0.name) },
            albumID: track.albumId,
            albumTitle: track.albumTitle,
            duration: track.durationMs.map { TimeInterval($0) / 1000 },
            availability: Availability(rawValue: track.availability),
            inLibrary: track.inLibrary,
            isExplicit: track.explicit ?? false,
            hasImage: track.hasImage
        )
    }
}

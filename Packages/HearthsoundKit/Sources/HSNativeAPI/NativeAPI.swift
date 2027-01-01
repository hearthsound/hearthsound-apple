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

    /// Creates a signed-in user.
    package init(
        id: String,
        username: String,
        displayName: String,
        isAdmin: Bool,
        canAcquire: Bool,
        canDownload: Bool
    ) {
        self.id = id
        self.username = username
        self.displayName = displayName
        self.isAdmin = isAdmin
        self.canAcquire = canAcquire
        self.canDownload = canDownload
    }
}

/// One page of search results across artists, albums and songs.
package struct SearchPage: Sendable, Hashable {
    /// The matching songs.
    package let songs: [Song]
    /// The matching albums.
    package let albums: [Album]
    /// The matching artists.
    package let artists: [Artist]
    /// Each result's relevance score, keyed by its entity id.
    package let scores: [String: Double]
    /// The cursor of the next page, when the search expects one.
    package let nextCursor: String?
    /// Whether the catalog sources did not answer in time.
    package let incomplete: Bool

    /// Creates a search page.
    ///
    /// - Parameters:
    ///   - songs: The matching songs.
    ///   - albums: The matching albums.
    ///   - artists: The matching artists.
    ///   - scores: Each result's relevance score, keyed by entity id.
    ///   - nextCursor: The cursor of the next page, when any.
    ///   - incomplete: Whether sources did not answer in time.
    package init(
        songs: [Song],
        albums: [Album],
        artists: [Artist],
        scores: [String: Double],
        nextCursor: String?,
        incomplete: Bool
    ) {
        self.songs = songs
        self.albums = albums
        self.artists = artists
        self.scores = scores
        self.nextCursor = nextCursor
        self.incomplete = incomplete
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

    /// Searches artists, albums and songs by text.
    ///
    /// - Parameters:
    ///   - text: The search text.
    ///   - kinds: The kinds to search, in any order.
    ///   - limit: The most hits per kind, clamped to 1 through 60.
    ///   - cursor: The cursor of the next page of one kind, when paging.
    /// - Returns: The mapped hits, their scores, the next cursor and whether
    ///   the catalog sources did not answer.
    package func search(
        _ text: String,
        kinds: [SearchKind],
        limit: Int = 30,
        cursor: String? = nil
    ) async throws -> SearchPage {
        let bounded = max(1, min(limit, 60))
        let kindsValue = kinds.isEmpty ? nil : kinds.map(\.rawValue).joined(separator: ",")
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.search(.init(query: .init(
                    q: text,
                    kinds: kindsValue,
                    limit: Int32(bounded),
                    cursor: cursor
                )))
            }
            switch output {
            case .ok(let response):
                let view = try response.body.json
                var scores: [String: Double] = [:]
                for track in view.tracks {
                    scores[track.id] = Double(track.score)
                }
                for album in view.albums {
                    scores[album.id] = Double(album.score)
                }
                for artist in view.artists {
                    scores[artist.id] = Double(artist.score)
                }
                return SearchPage(
                    songs: view.tracks.map(Self.song(from:)),
                    albums: view.albums.map(Self.album(from:)),
                    artists: view.artists.map(Self.artist(from:)),
                    scores: scores,
                    nextCursor: view.nextCursor,
                    incomplete: view.incomplete
                )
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

    /// Lists the account's active credentials of one kind, newest first.
    ///
    /// - Parameter kind: Whether to list API keys or app passwords.
    /// - Returns: The credentials, without their secrets.
    /// - Throws: `HSError` when the request fails.
    package func credentials(_ kind: CredentialKind) async throws -> [Credential] {
        let context = NativeCallContext()
        do {
            switch kind {
            case .apiKey:
                let output = try await NativeCallContextKey.$current.withValue(context) {
                    try await client.listApiKeys(.init())
                }
                switch output {
                case .ok(let response):
                    return try response.body.json.map(Self.credential(from:))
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
            case .appPassword:
                let output = try await NativeCallContextKey.$current.withValue(context) {
                    try await client.listAppPasswords(.init())
                }
                switch output {
                case .ok(let response):
                    return try response.body.json.map(Self.credential(from:))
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
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Creates a credential of one kind, under a name the listener chose.
    ///
    /// The answer carries the secret; the server never shows it again.
    ///
    /// - Parameters:
    ///   - kind: Whether to create an API key or an app password.
    ///   - name: What the credential is for, checked by the server.
    /// - Returns: The new credential and its secret.
    /// - Throws: `HSError` when the request fails, `.invalid` for a refused name.
    package func createCredential(
        _ kind: CredentialKind,
        name: String
    ) async throws -> CreatedCredential {
        let context = NativeCallContext()
        do {
            switch kind {
            case .apiKey:
                let output = try await NativeCallContextKey.$current.withValue(context) {
                    try await client.createApiKey(body: .json(.init(name: name)))
                }
                switch output {
                case .created(let response):
                    let created = try response.body.json
                    return CreatedCredential(
                        credential: Self.credential(from: created.value1),
                        secret: created.value2.secret
                    )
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
            case .appPassword:
                let output = try await NativeCallContextKey.$current.withValue(context) {
                    try await client.createAppPassword(body: .json(.init(name: name)))
                }
                switch output {
                case .created(let response):
                    let created = try response.body.json
                    return CreatedCredential(
                        credential: Self.credential(from: created.value1),
                        secret: created.value2.secret
                    )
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
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Revokes one credential of the account.
    ///
    /// - Parameters:
    ///   - kind: Whether to revoke an API key or an app password.
    ///   - id: The credential's client id (`ak_...` or `ap_...`).
    /// - Throws: `HSError` when the request fails, `.notFound` for a credential the account no longer has.
    package func revokeCredential(_ kind: CredentialKind, id: String) async throws {
        let context = NativeCallContext()
        do {
            switch kind {
            case .apiKey:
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
            case .appPassword:
                let output = try await NativeCallContextKey.$current.withValue(context) {
                    try await client.revokeAppPassword(.init(path: .init(id: id)))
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
            }
        } catch let error as HSError {
            throw error
        } catch {
            if let error = NativeErrorUnwrap.hsError(from: error) { throw error }
            throw HSError.decoding
        }
    }

    /// Maps an API key as the server lists it.
    ///
    /// - Parameter key: The generated key view.
    /// - Returns: The credential, with its prefix and dates.
    static func credential(from key: Components.Schemas.ApiKeyView) -> Credential {
        Credential(
            id: key.id,
            name: key.name,
            prefix: key.prefix,
            createdAt: Date(timeIntervalSince1970: Double(key.createdAt) / 1000),
            lastUsedAt: key.lastUsedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        )
    }

    /// Maps an app password as the server lists it.
    ///
    /// - Parameter password: The generated app password view.
    /// - Returns: The credential, which has no prefix.
    static func credential(from password: Components.Schemas.AppPasswordView) -> Credential {
        Credential(
            id: password.id,
            name: password.name,
            createdAt: Date(timeIntervalSince1970: Double(password.createdAt) / 1000),
            lastUsedAt: password.lastUsedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        )
    }

    /// Queues one collection and maps its items to songs.
    ///
    /// - Parameter collection: The collection to read.
    /// - Returns: The songs in the collection's own order.
    /// - Throws: `HSError` when the request fails. A random set is read
    ///   through the REST client, so this throws `.invalid` for it.
    package func songs(in collection: SongCollection) async throws -> [Song] {
        switch collection {
        case .album(let id):
            return try await albumPage(id: id).songs
        case .liked, .playlist, .artist:
            return try await queueSongs(source: collection.key)
        case .library(let order):
            switch order {
            case .sorted(let sort):
                return try await queueSongs(source: "songs", sort: sort.rawValue)
            case .genre(let name):
                return try await queueSongs(source: "songs", genre: name)
            }
        case .artistTop(let id):
            return try await artistTopSongs(id: id, limit: 100)
        case .artistPreview(let id):
            return try await artistTopSongs(id: id, limit: 5)
        case .random, .downloaded:
            throw HSError.invalid(detail: nil)
        }
    }

    /// Reads one album's page and its tracks.
    ///
    /// - Parameter id: The album's client id.
    /// - Returns: The album's details and its tracks.
    /// - Throws: `HSError` when the request fails.
    package func albumPage(id: String) async throws -> (detail: AlbumDetail, songs: [Song]) {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.albumPage(path: .init(id: id))
            }
            switch output {
            case .ok(let response):
                let page = try response.body.json
                return (Self.albumDetail(from: page), page.tracks.map(Self.song(from:)))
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

    /// Reads one artist's page and its top songs.
    ///
    /// - Parameter id: The artist's client id.
    /// - Returns: The artist's details and its top songs.
    /// - Throws: `HSError` when the request fails.
    package func artistPage(id: String) async throws -> (detail: ArtistDetail, topSongs: [Song]) {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.artistPage(path: .init(id: id))
            }
            switch output {
            case .ok(let response):
                let page = try response.body.json
                return (Self.artistDetail(from: page), page.topTracks.map(Self.song(from:)))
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

    /// Reads an artist's top songs.
    ///
    /// - Parameters:
    ///   - id: The artist's client id.
    ///   - limit: The most songs to return, 1 through 100.
    /// - Returns: The top songs.
    /// - Throws: `HSError` when the request fails.
    package func artistTopSongs(id: String, limit: Int = 100) async throws -> [Song] {
        let bounded = Int32(max(1, min(limit, 100)))
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.artistTopTracks(
                    path: .init(id: id),
                    query: .init(limit: bounded)
                )
            }
            switch output {
            case .ok(let response):
                let view = try response.body.json
                return view.tracks.map(Self.song(from:))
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

    /// Reads the queue of a collection and maps its items to songs.
    ///
    /// - Parameters:
    ///   - source: The collection's key, such as `liked` or `playlist:<id>`.
    ///   - sort: The sort order of the library songs, when any.
    ///   - genre: The genre of the library songs, when any.
    /// - Returns: The songs in the collection's own order.
    /// - Throws: `HSError` when the request fails.
    private func queueSongs(source: String, sort: String? = nil, genre: String? = nil) async throws -> [Song] {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.collectionQueue(query: .init(
                    source: source,
                    sort: sort,
                    genre: genre
                ))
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
                try await client.listRecent(query: .init(limit: 100))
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
        var id: String?
        var stationSeed: Components.Schemas.RadioSeedRequest?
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
        case .station(let value):
            kind = "station"
            id = nil
            stationSeed = .init(genre: value.genreName, id: value.entityID, kind: value.kind)
        }
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.recordRecent(body: .json(.init(id: id, kind: kind, seed: stationSeed)))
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

    /// Starts a radio station and returns its session and first songs.
    ///
    /// The songs are mapped with `inLibrary: false`; real library membership
    /// arrives through `onSongRead` when a song is looked up to play.
    ///
    /// - Parameters:
    ///   - seed: The station seed, or the songs Autoplay builds its station from.
    ///   - excluding: Song ids the station must not serve, such as the queue.
    /// - Returns: The station session and the first songs.
    /// - Throws: `HSError` when the request fails.
    package func startRadio(_ seed: RadioSeed, excluding: [String]) async throws -> StartedStation {
        let requestSeed: Components.Schemas.RadioSeedRequest
        switch seed {
        case .station(let value):
            requestSeed = .init(genre: value.genreName, id: value.entityID, kind: value.kind)
        case .queue(let tracks):
            requestSeed = .init(kind: "queue", tracks: tracks)
        }
        let body = Components.Schemas.RadioStartRequest(
            count: nil,
            exclude: excluding.isEmpty ? nil : excluding,
            seed: requestSeed
        )
        let context = NativeCallContext()
        // The server may search its music sources for over 20 seconds before it answers.
        context.timeout = 90
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.startRadio(body: .json(body))
            }
            switch output {
            case .ok(let response):
                let view = try response.body.json
                let session = StationSession(
                    id: view.id,
                    seed: StationSeed(kind: view.kind, id: view.seedId, genre: view.genre),
                    title: view.title
                )
                let songs = view.items.map { Self.song(from: $0).withInLibrary(false) }
                return StartedStation(session: session, songs: songs)
            case .badRequest(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 400, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .notFound(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 404, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .unprocessableContent(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 422, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .serviceUnavailable(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 503, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode, payload: payload, retryAfter: context.retryAfter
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

    /// Serves the next songs of a station.
    ///
    /// - Parameters:
    ///   - session: The station's server session id.
    ///   - count: How many songs to ask for.
    ///   - excluding: Song ids the station must not serve.
    /// - Returns: The next songs; an empty list means the station ran out.
    /// - Throws: `HSError` when the request fails.
    package func nextRadioSongs(session: String, count: Int, excluding: [String]) async throws -> [Song] {
        let body = Components.Schemas.RadioNextRequest(
            count: Int32(count),
            exclude: excluding.isEmpty ? nil : excluding
        )
        let context = NativeCallContext()
        // The server may search its music sources for over 20 seconds before it answers.
        context.timeout = 90
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.nextRadioTracks(path: .init(id: session), body: .json(body))
            }
            switch output {
            case .ok(let response):
                let view = try response.body.json
                return view.items.map { Self.song(from: $0).withInLibrary(false) }
            case .badRequest(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 400, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .notFound(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 404, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .serviceUnavailable(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 503, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode, payload: payload, retryAfter: context.retryAfter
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

    /// Reads the listener's Autoplay and artist-spacing settings.
    ///
    /// The settings endpoint types each value as an object but sends booleans
    /// and numbers, so this reads the raw JSON tolerantly: a value of any other
    /// type is ignored, and spacing is clamped to 1 to 10.
    ///
    /// - Returns: The stored preferences, with defaults for missing values.
    /// - Throws: `HSError` when the request fails.
    package func radioPreferences() async throws -> RadioPreferences {
        let request = connection.native("/me/settings")
        let (data, response) = try await http.data(for: request)
        switch response.statusCode {
        case 200:
            struct Settings: Decodable {
                let settings: [Entry]
            }
            struct Entry: Decodable {
                let key: String
                let value: TolerantValue?
            }
            struct TolerantValue: Decodable {
                let bool: Bool?
                let int: Int?

                init(from decoder: Decoder) throws {
                    let container = try decoder.singleValueContainer()
                    if let value = try? container.decode(Bool.self) {
                        bool = value
                        int = nil
                    } else if let value = try? container.decode(Int.self) {
                        bool = nil
                        int = value
                    } else {
                        bool = nil
                        int = nil
                    }
                }
            }
            let decoded = try JSONDecoder().decode(Settings.self, from: data)
            var preferences = RadioPreferences()
            for entry in decoded.settings {
                switch entry.key {
                case "radio.autoplay":
                    if let value = entry.value?.bool {
                        preferences.isAutoplayOn = value
                    }
                case "radio.artist_spacing":
                    if let value = entry.value?.int {
                        preferences.artistSpacing = RadioPreferences.clampedSpacing(value)
                    }
                default:
                    break
                }
            }
            return preferences
        default:
            throw NativeProblemMapping.error(
                status: response.statusCode,
                body: data,
                retryAfter: HTTPHeaderLookup.retryAfter(in: response)
            )
        }
    }

    /// Saves whether Autoplay is on.
    ///
    /// - Parameter isAutoplayOn: The new choice.
    /// - Throws: `HSError` when the request fails.
    package func setAutoplay(_ isAutoplayOn: Bool) async throws {
        try await setRadioSettings(["radio.autoplay": isAutoplayOn])
    }

    /// Saves how many songs play on a station before the same artist comes back.
    ///
    /// - Parameter spacing: The spacing, clamped to 1 to 10.
    /// - Throws: `HSError` when the request fails.
    package func setArtistSpacing(_ spacing: Int) async throws {
        try await setRadioSettings(["radio.artist_spacing": RadioPreferences.clampedSpacing(spacing)])
    }

    /// Sends one settings patch and maps a refused answer to `HSError`.
    ///
    /// - Parameter values: The setting values by key.
    /// - Throws: `HSError` when the request fails.
    private func setRadioSettings(_ values: [String: Any]) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["settings": values])
        let request = connection.native("/me/settings", method: "PATCH", body: body)
        let (data, response) = try await http.data(for: request)
        switch response.statusCode {
        case 200, 204:
            return
        default:
            throw NativeProblemMapping.error(
                status: response.statusCode,
                body: data,
                retryAfter: HTTPHeaderLookup.retryAfter(in: response)
            )
        }
    }

    /// Reads the recommended stations the server builds from what the caller listens to.
    ///
    /// Cards of an unknown kind are skipped.
    ///
    /// - Parameter limit: How many stations to ask for, 1 to 24.
    /// - Returns: The station cards, in server order.
    /// - Throws: `HSError` when the request fails.
    package func stations(limit: Int) async throws -> [Station] {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.listRadioStations(query: .init(limit: Int32(limit)))
            }
            switch output {
            case .ok(let response):
                let list = try response.body.json
                return list.stations.compactMap(Self.station(from:))
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode, payload: payload, retryAfter: context.retryAfter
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

    /// Maps a generated station card to the station model, skipping unknown kinds.
    ///
    /// - Parameter view: The generated station card.
    /// - Returns: The mapped station, or nil for an unknown kind or a missing value.
    static func station(from view: Components.Schemas.RadioStationView) -> Station? {
        guard let seed = StationSeed(kind: view.kind, id: view.id, genre: view.genre) else {
            return nil
        }
        return Station(seed: seed, title: view.title, subtitle: view.subtitle, covers: view.covers)
    }

    /// Adds every song of a collection to a playlist.
    ///
    /// - Parameters:
    ///   - id: The playlist's client id.
    ///   - collection: The collection to append: an album, an artist or a playlist.
    /// - Throws: `HSError` when the request fails; `.notFound` for an artist not in the caller's library.
    package func addToPlaylist(id: String, collection: SongCollection) async throws {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.addPlaylistTracks(
                    path: .init(id: id),
                    body: .json(.init(source: collection.key))
                )
            }
            switch output {
            case .ok:
                return
            case .badRequest(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 400, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .notFound(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 404, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode, payload: payload, retryAfter: context.retryAfter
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

    /// Stores a playlist's new order in one request.
    ///
    /// - Parameters:
    ///   - id: The playlist's client id.
    ///   - order: The playlist's current zero-based positions, in their new order.
    /// - Throws: `HSError` when the request fails; `.invalid` when the order is not a permutation.
    package func reorderPlaylist(id: String, order: [Int]) async throws {
        let context = NativeCallContext()
        do {
            let output = try await NativeCallContextKey.$current.withValue(context) {
                try await client.reorderPlaylist(
                    path: .init(id: id),
                    body: .json(.init(order: order.map { Int32($0) }))
                )
            }
            switch output {
            case .noContent:
                return
            case .badRequest(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 400, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .unauthorized(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 401, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .notFound(let response):
                let problem = try? response.body.applicationProblemJson
                throw NativeProblemMapping.error(
                    status: 404, code: problem?.code, detail: problem?.detail, retryAfter: context.retryAfter
                )
            case .undocumented(let statusCode, let payload):
                let error = await NativeProblemMapping.error(
                    status: statusCode, payload: payload, retryAfter: context.retryAfter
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

    /// Lists the services the account may link.
    ///
    /// The form schema and the stored configuration are read as raw JSON, because the generated client
    /// types them as empty objects. A service whose body cannot be read is left out.
    ///
    /// - Returns: The services, in the server's order.
    /// - Throws: `HSError` when the request fails.
    package func services() async throws -> [ConnectedService] {
        let (data, response) = try await http.data(for: connection.native("/me/providers"))
        guard response.statusCode == 200 else {
            throw NativeProblemMapping.error(
                status: response.statusCode,
                body: data,
                retryAfter: HTTPHeaderLookup.retryAfter(in: response)
            )
        }
        guard let body = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw HSError.decoding
        }
        return (body["providers"]?.array ?? []).compactMap(Self.service(from:))
    }

    /// Saves the account's configuration for a service that links with a form.
    ///
    /// - Parameters:
    ///   - slug: The service's instance slug.
    ///   - config: The whole configuration, with `[sealed]` for every secret the listener did not retype.
    /// - Returns: The service as the server stored it.
    /// - Throws: `HSError` when the request fails: `.invalid` with the server's reason, `.notFound` for a
    ///   service that is gone, `.conflict` for a browser service, `.server(status: 502)` when the service
    ///   did not answer.
    package func saveService(slug: String, config: [String: JSONValue]) async throws -> ConnectedService {
        let payload: Data
        do {
            payload = try JSONEncoder().encode(JSONValue.object(["config": .object(config)]))
        } catch {
            throw HSError.decoding
        }
        let request = connection.native(
            "/me/providers/\(Self.pathComponent(slug))/config",
            method: "PUT",
            body: payload
        )
        let (data, response) = try await http.data(for: request)
        guard response.statusCode == 200 else {
            throw NativeProblemMapping.error(
                status: response.statusCode,
                body: data,
                retryAfter: HTTPHeaderLookup.retryAfter(in: response)
            )
        }
        return try Self.service(from: data)
    }

    /// Saves how often a linked service refreshes its generated playlists.
    ///
    /// - Parameters:
    ///   - slug: The service's instance slug.
    ///   - frequency: The chosen frequency.
    ///   - hour: The hour of the day in the server's time zone, 0 to 23; ignored for an hourly frequency.
    ///   - minute: The minute of the hour, 0 to 59; ignored for an hourly frequency.
    /// - Returns: The service with its new schedule.
    /// - Throws: `HSError` when the request fails: `.invalid` with the server's reason, `.notFound` when
    ///   the service is gone or not linked.
    package func saveSchedule(
        slug: String,
        frequency: ScheduleFrequency,
        hour: Int,
        minute: Int
    ) async throws -> ConnectedService {
        let time = PlaylistSchedule.timeText(frequency: frequency, hour: hour, minute: minute)
        let payload: Data
        do {
            payload = try JSONEncoder().encode(JSONValue.object([
                "frequency": .string(frequency.rawValue),
                "time": time.map { JSONValue.string($0) } ?? .null,
            ]))
        } catch {
            throw HSError.decoding
        }
        let request = connection.native(
            "/me/providers/\(Self.pathComponent(slug))/playlist-schedule",
            method: "PUT",
            body: payload
        )
        let (data, response) = try await http.data(for: request)
        guard response.statusCode == 200 else {
            throw NativeProblemMapping.error(
                status: response.statusCode,
                body: data,
                retryAfter: HTTPHeaderLookup.retryAfter(in: response)
            )
        }
        return try Self.service(from: data)
    }

    /// Unlinks a service from the account, discarding the plays that wait for delivery.
    ///
    /// - Parameter slug: The service's instance slug.
    /// - Throws: `HSError` when the request fails, `.notFound` when the service is not linked.
    package func disconnectService(slug: String) async throws {
        let request = connection.native(
            "/me/providers/\(Self.pathComponent(slug))/link",
            method: "DELETE"
        )
        let (data, response) = try await http.data(for: request)
        guard response.statusCode == 204 else {
            throw NativeProblemMapping.error(
                status: response.statusCode,
                body: data,
                retryAfter: HTTPHeaderLookup.retryAfter(in: response)
            )
        }
    }

    /// Maps one service as its answer describes it.
    ///
    /// - Parameter json: The service object.
    /// - Returns: The service, or nil when the object lacks the fields every service has.
    static func service(from json: JSONValue) -> ConnectedService? {
        guard let slug = json["slug"]?.string, !slug.isEmpty, let name = json["displayName"]?.string else {
            return nil
        }
        let form = json["userConfig"].flatMap { config -> ServiceForm? in
            guard let schema = config["schema"] else { return nil }
            return ServiceForm(schema: schema, uiSchema: config["uiSchema"])
        }
        return ConnectedService(
            slug: slug,
            name: name,
            layers: (json["layers"]?.array ?? []).compactMap(\.string),
            linksInBrowser: json["linkMethod"]?.string != "config",
            form: form,
            isLinked: json["linked"]?.bool ?? false,
            accountName: json["accountName"]?.string,
            config: json["config"]?.object ?? [:],
            waitingPlays: json["pendingScrobbles"]?.int ?? 0,
            failedPlays: json["failedScrobbles"]?.int ?? 0,
            lastError: json["lastError"]?.string,
            schedule: json["playlistSchedule"].flatMap(PlaylistSchedule.init(json:))
        )
    }

    /// Decodes one service's answer.
    ///
    /// - Parameter data: The answer body.
    /// - Returns: The mapped service.
    /// - Throws: `HSError.decoding` when the body is not a service this app can show.
    private static func service(from data: Data) throws -> ConnectedService {
        guard let body = try? JSONDecoder().decode(JSONValue.self, from: data),
              let service = Self.service(from: body)
        else {
            throw HSError.decoding
        }
        return service
    }

    /// Percent-encodes one path component, such as a service slug.
    ///
    /// - Parameter component: The component to encode.
    /// - Returns: The encoded component.
    private static func pathComponent(_ component: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return component.addingPercentEncoding(withAllowedCharacters: allowed) ?? component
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
            canDownload: user.permissions.download
        )
    }

    /// Maps a queue item to the song model.
    ///
    /// The queue item carries no library, explicit or artwork flag. The store
    /// keeps the stored flags for songs it already holds, and the library
    /// sync reads real library membership from the availability endpoint for
    /// the queue collections it stores.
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
            hasImage: true,
            feedback: Feedback(
                isLiked: item.liked,
                isDisliked: item.disliked,
                rating: Int(item.rating ?? 0)
            )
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
                playedAt: playedAt,
                edition: album.edition.flatMap { $0.isEmpty ? nil : $0 },
                year: album.year.flatMap { $0 > 0 ? Int($0) : nil }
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
                playedAt: playedAt,
                covers: playlist.covers,
                songCount: Int(playlist.songCount)
            )
        case "station":
            guard let view = item.station, let station = Self.station(from: view) else { return nil }
            return RecentItem(
                kind: .station,
                itemID: station.seed.key,
                title: station.title,
                subtitle: station.subtitle,
                playedAt: playedAt,
                covers: station.covers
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
            hasImage: track.hasImage,
            feedback: Feedback(
                isLiked: track.liked,
                isDisliked: track.disliked,
                rating: Int(track.rating ?? 0)
            )
        )
    }

    /// Maps a generated album summary to the album model.
    ///
    /// - Parameter album: The generated album summary.
    /// - Returns: The mapped album.
    static func album(from album: Components.Schemas.AlbumSummary) -> Album {
        Album(
            id: album.id,
            title: album.title,
            artistLine: album.displayArtist ?? "",
            edition: album.edition.flatMap { $0.isEmpty ? nil : $0 },
            year: album.year.flatMap { $0 > 0 ? Int($0) : nil },
            artistIDs: album.artistId.map { [$0] } ?? [],
            inLibrary: album.inLibrary,
            albumType: album.albumType.flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    /// Maps a generated artist summary to the artist model.
    ///
    /// - Parameter artist: The generated artist summary.
    /// - Returns: The mapped artist.
    static func artist(from artist: Components.Schemas.ArtistSummary) -> Artist {
        Artist(id: artist.id, name: artist.name, inLibrary: artist.inLibrary)
    }

    /// Maps a generated album page's scalar fields to the album detail model.
    ///
    /// - Parameter page: The generated album page.
    /// - Returns: The album detail, without its tracks.
    static func albumDetail(from page: Components.Schemas.AlbumPage) -> AlbumDetail {
        AlbumDetail(
            id: page.id,
            title: page.title,
            edition: page.edition.flatMap { $0.isEmpty ? nil : $0 },
            artistLine: page.displayArtist ?? "",
            artists: page.artists.map { ArtistCredit(id: $0.id, name: $0.name) },
            releaseDate: page.releaseDate.flatMap { $0.isEmpty ? nil : $0 },
            year: page.year.flatMap { $0 > 0 ? Int($0) : nil },
            albumType: page.albumType.flatMap { $0.isEmpty ? nil : $0 },
            trackCount: page.trackCount.map { Int($0) },
            duration: page.durationMs.map { TimeInterval($0) / 1000 },
            inLibrary: page.inLibrary,
            feedback: Feedback(
                isLiked: page.liked,
                isDisliked: page.disliked,
                rating: Int(page.rating ?? 0)
            ),
            moreByArtist: page.moreByArtist.map(Self.album(from:)),
            isComplete: page.complete
        )
    }

    /// Maps a generated artist page to the artist detail model.
    ///
    /// - Parameter page: The generated artist page.
    /// - Returns: The artist detail.
    static func artistDetail(from page: Components.Schemas.ArtistPage) -> ArtistDetail {
        ArtistDetail(
            id: page.id,
            name: page.name,
            biography: page.biography.flatMap { $0.isEmpty ? nil : $0 },
            links: page.links.map { ArtistLink(kind: $0.kind, url: $0.url) },
            inLibrary: page.inLibrary,
            feedback: Feedback(
                isLiked: page.liked,
                isDisliked: page.disliked,
                rating: Int(page.rating ?? 0)
            ),
            albums: page.albums.map(Self.album(from:)),
            similarArtists: page.similarArtists.map(Self.artist(from:)),
            isComplete: page.complete
        )
    }
}

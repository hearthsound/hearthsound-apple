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

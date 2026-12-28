// SPDX-License-Identifier: MPL-2.0
// NativeAPITests: sign-in flow, problem mapping, search and session mapping,
// system info, setup status, image and key revocation against a stub server.
import Foundation
import HSModel
import HSNativeAPI
import HSTestSupport
import HSTransport
import Testing

/// A thread-safe collector for log lines.
private final class LogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    /// Appends one line.
    func append(_ message: String) {
        lock.lock()
        lines.append(message)
        lock.unlock()
    }

    /// A snapshot of the lines collected so far.
    var messages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

/// A quiet log for tests that do not inspect the log.
private func quietLog() -> HSLog {
    HSLog { _, _ in }
}

/// JSON response data.
private func jsonData(_ text: String) -> Data {
    Data(text.utf8)
}

private let loginSuccessJSON = """
{
  "csrfToken": "csrf123",
  "expiresAt": 1700000000000,
  "user": {
    "id": "us_1",
    "username": "admin",
    "displayName": "Admin",
    "isAdmin": true,
    "permissions": {"acquire": true, "download": true, "upload": false},
    "createdAt": 1,
    "updatedAt": 2
  }
}
"""

private let createdKeyJSON = """
{
  "id": "ak_1",
  "name": "Hearthsound on iPhone",
  "prefix": "hs_abcd",
  "createdAt": 1700000000001,
  "secret": "hs_secret_value"
}
"""

private let forbiddenProblemJSON = """
{
  "type": "https://hearthsound.app/problems/quota-exceeded",
  "title": "Quota exceeded",
  "status": 403,
  "code": "quota-exceeded",
  "detail": "Daily quota spent"
}
"""

@Suite("HSNativeAPI")
struct NativeAPITests {
    /// Checks sign-in order, cookies, CSRF headers, the logout, and that the
    /// password and key never reach the log.
    @Test func signInOrderAndHeaders() async throws {
        let capture = LogCapture()
        let server = StubServer { request in
            let httpHeaders = ["Content-Type": "application/json"]
            switch request.path {
            case "/api/v1/auth/login":
                return StubResponse.data(
                    jsonData(loginSuccessJSON),
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "hs_session=sess123; Path=/; HttpOnly",
                    ]
                )
            case "/api/v1/me/api-keys":
                return StubResponse.data(
                    jsonData(createdKeyJSON),
                    status: 201,
                    headers: httpHeaders
                )
            case "/api/v1/auth/logout":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            default:
                return StubResponse(status: 404, headers: httpHeaders, body: .data(Data("{}".utf8)))
            }
        }
        defer { server.stop() }

        let client = HTTPClient(log: HSLog { _, message in capture.append(message) })
        defer { client.invalidate() }
        let service = SignInService(http: client)
        let result = try await service.signIn(
            address: server.baseURL,
            username: "admin",
            password: "super secret password",
            keyName: "Hearthsound on iPhone"
        )

        #expect(result.0.id == "us_1")
        #expect(result.0.username == "admin")
        #expect(result.0.displayName == "Admin")
        #expect(result.0.isAdmin)
        #expect(result.0.canAcquire)
        #expect(result.0.canDownload)
        #expect(!result.0.canUpload)
        #expect(result.key == "hs_secret_value")
        #expect(result.keyID == "ak_1")

        let requests = server.requests
        #expect(requests.map(\.path) == [
            "/api/v1/auth/login",
            "/api/v1/me/api-keys",
            "/api/v1/auth/logout",
        ])
        let login = requests[0]
        #expect(login.method == "POST")
        #expect(login.header("content-type") == "application/json")
        let loginBody = try #require(login.bodyString)
        #expect(loginBody.contains("\"username\":\"admin\""))
        #expect(loginBody.contains("\"password\":\"super secret password\""))

        let create = requests[1]
        #expect(create.method == "POST")
        #expect(create.header("cookie") == "hs_session=sess123")
        #expect(create.header("x-hearthsound-csrf") == "csrf123")
        let createBody = try #require(create.bodyString)
        #expect(createBody.contains("Hearthsound on iPhone"))

        let logout = requests[2]
        #expect(logout.method == "POST")
        #expect(logout.header("cookie") == "hs_session=sess123")
        #expect(logout.header("x-hearthsound-csrf") == "csrf123")

        let lines = capture.messages
        #expect(lines.count >= 3)
        for line in lines {
            #expect(!line.contains("super secret password"))
            #expect(!line.contains("hs_secret_value"))
        }
    }

    /// Checks that the temporary session is logged out even when key creation fails.
    @Test func logoutAfterFailedKeyCreation() async throws {
        let server = StubServer { request in
            switch request.path {
            case "/api/v1/auth/login":
                return StubResponse.data(
                    jsonData(loginSuccessJSON),
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "hs_session=sess123; Path=/; HttpOnly",
                    ]
                )
            case "/api/v1/me/api-keys":
                return StubResponse.data(
                    jsonData(forbiddenProblemJSON),
                    status: 403,
                    headers: ["Content-Type": "application/problem+json"]
                )
            case "/api/v1/auth/logout":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            default:
                return StubResponse(status: 404, headers: [:], body: .data(Data()))
            }
        }
        defer { server.stop() }

        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let service = SignInService(http: client)
        var caught: HSError?
        do {
            _ = try await service.signIn(
                address: server.baseURL,
                username: "admin",
                password: "pw",
                keyName: "Hearthsound on iPhone"
            )
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .forbidden(reason: "quota-exceeded"))
        #expect(server.requests.map(\.path) == [
            "/api/v1/auth/login",
            "/api/v1/me/api-keys",
            "/api/v1/auth/logout",
        ])
        let logout = try #require(server.requests.last)
        #expect(logout.header("cookie") == "hs_session=sess123")
        #expect(logout.header("x-hearthsound-csrf") == "csrf123")
    }

    /// Checks a wrong password maps to unauthorized without creating a key.
    @Test func wrongPasswordIsUnauthorized() async throws {
        let server = StubServer { request in
            if request.path == "/api/v1/auth/login" {
                return StubResponse.data(
                    jsonData("""
                    {"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated","detail":"Wrong username or password."}
                    """),
                    status: 401,
                    headers: ["Content-Type": "application/problem+json"]
                )
            }
            return StubResponse(status: 204, headers: [:], body: .data(Data()))
        }
        defer { server.stop() }

        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let service = SignInService(http: client)
        var caught: HSError?
        do {
            _ = try await service.signIn(address: server.baseURL, username: "admin", password: "bad", keyName: "k")
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .unauthorized)
        #expect(server.requests.map(\.path) == ["/api/v1/auth/login"])
    }

    /// Checks every native problem mapping through the generated session call.
    @Test func problemMapping() async throws {
        struct Case {
            let status: Int
            let headers: [String: String]
            let body: String
            let expected: HSError
        }
        let problemHeaders = ["Content-Type": "application/problem+json"]
        let cases: [Case] = [
            Case(
                status: 401,
                headers: problemHeaders,
                body: #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated","detail":"No"}"#,
                expected: .unauthorized
            ),
            Case(
                status: 403,
                headers: problemHeaders,
                body: #"{"type":"https://hearthsound.app/problems/permission-denied","title":"Forbidden","status":403,"code":"permission-denied","detail":"No"}"#,
                expected: .forbidden(reason: "permission-denied")
            ),
            Case(
                status: 404,
                headers: problemHeaders,
                body: #"{"type":"https://hearthsound.app/problems/not-found","title":"Not found","status":404,"code":"not-found","detail":"Gone"}"#,
                expected: .notFound
            ),
            Case(
                status: 409,
                headers: problemHeaders,
                body: #"{"type":"https://hearthsound.app/problems/conflict","title":"Conflict","status":409,"code":"conflict","detail":"Conflict detail"}"#,
                expected: .conflict(detail: "Conflict detail")
            ),
            Case(
                status: 429,
                headers: ["Content-Type": "application/problem+json", "Retry-After": "7"],
                body: #"{"type":"https://hearthsound.app/problems/rate-limited","title":"Rate limited","status":429,"code":"rate-limited","detail":"Wait"}"#,
                expected: .rateLimited(after: 7)
            ),
            Case(
                status: 503,
                headers: ["Content-Type": "application/problem+json", "Retry-After": "12"],
                body: #"{"type":"https://hearthsound.app/problems/unavailable","title":"Unavailable","status":503,"code":"unavailable","detail":"Later"}"#,
                expected: .unavailable(after: 12)
            ),
            Case(
                status: 400,
                headers: problemHeaders,
                body: #"{"type":"https://hearthsound.app/problems/invalid-request","title":"Invalid","status":400,"code":"invalid-request","detail":"Bad"}"#,
                expected: .invalid(detail: "Bad")
            ),
            Case(
                status: 418,
                headers: ["Content-Type": "text/plain"],
                body: "teapot",
                expected: .server(status: 418)
            ),
            Case(
                status: 403,
                headers: ["Content-Type": "text/plain"],
                body: "no problem document",
                expected: .forbidden(reason: nil)
            ),
        ]

        for testCase in cases {
            let server = StubServer { _ in
                StubResponse(
                    status: testCase.status,
                    headers: testCase.headers,
                    body: .data(jsonData(testCase.body))
                )
            }
            defer { server.stop() }
            let client = HTTPClient(log: quietLog())
            defer { client.invalidate() }
            let connection = ServerConnection(address: server.baseURL, apiKey: "test-key", clientName: "hearthsound-ios-test")
            let api = NativeAPI(connection: connection, http: client)
            var caught: HSError?
            do {
                _ = try await api.session()
            } catch let error as HSError {
                caught = error
            }
            #expect(caught == testCase.expected, "status \(testCase.status)")
            #expect(server.requests.first?.header("authorization") == "Bearer test-key")
        }
    }

    /// Checks search maps tracks with a null album and duration and sends the
    /// song-only query with the bearer header.
    @Test func searchMapsSongs() async throws {
        let server = StubServer { _ in
            StubResponse.data(
                jsonData("""
                {
                  "tracks": [
                    {"id":"tr_1","title":"Fixture Song 1","artists":[{"id":"ar_1","name":"Fixture Artist"}],
                     "availability":"remote","inLibrary":false,"liked":false,"disliked":false,
                     "hasImage":true,"score":1.0,"durationMs":180000},
                    {"id":"tr_2","title":"No Album","artists":[],
                     "availability":"local","inLibrary":true,"liked":false,"disliked":false,
                     "hasImage":false,"score":0.5}
                  ],
                  "albums": [],
                  "artists": [],
                  "incomplete": true
                }
                """),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "test-key", clientName: "hearthsound-ios-test")
        let api = NativeAPI(connection: connection, http: client)

        let result = try await api.search("Fixture", kinds: [.tracks], limit: 30)
        #expect(result.incomplete)
        #expect(result.songs.count == 2)
        #expect(result.albums.isEmpty)
        #expect(result.artists.isEmpty)
        #expect(result.scores["tr_1"] == 1.0)
        #expect(result.nextCursor == nil)
        let first = result.songs[0]
        #expect(first.id == "tr_1")
        #expect(first.title == "Fixture Song 1")
        #expect(first.artistLine == "Fixture Artist")
        #expect(first.albumID == nil)
        #expect(first.albumTitle == nil)
        #expect(first.duration == 180)
        #expect(first.availability == .remote)
        #expect(!first.inLibrary)
        #expect(!first.isExplicit)
        #expect(first.hasImage)
        let second = result.songs[1]
        #expect(second.albumID == nil)
        #expect(second.duration == nil)
        #expect(second.availability == .local)
        #expect(second.inLibrary)

        let request = try #require(server.requests.first)
        #expect(request.method == "GET")
        #expect(request.path == "/api/v1/search")
        #expect(request.queryValue("q") == "Fixture")
        #expect(request.queryValue("kinds") == "tracks")
        #expect(request.queryValue("limit") == "30")
        #expect(request.header("authorization") == "Bearer test-key")
    }

    /// Checks session maps user fields and permissions.
    @Test func sessionMapping() async throws {
        let server = StubServer { _ in
            StubResponse.data(
                jsonData("""
                {
                  "credential": "apiKey",
                  "user": {
                    "id": "us_1", "username": "admin", "displayName": "Admin",
                    "isAdmin": true,
                    "permissions": {"acquire": true, "download": false, "upload": true},
                    "createdAt": 1, "updatedAt": 2
                  }
                }
                """),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let api = NativeAPI(connection: connection, http: client)
        let user = try await api.session()
        #expect(user.id == "us_1")
        #expect(user.username == "admin")
        #expect(user.displayName == "Admin")
        #expect(user.isAdmin)
        #expect(user.canAcquire)
        #expect(!user.canDownload)
        #expect(user.canUpload)
    }

    /// Checks system info maps the version, API version and acquisition layer.
    @Test func systemInfoMapping() async throws {
        func infoJSON(acquisitionInstances: String) -> String {
            """
            {
              "apiVersion": 1,
              "serverType": "hearthsound",
              "version": "0.7.2",
              "features": {"acquireOnPlaylistAdd": false, "acquireOnSave": false, "serverBrowse": true, "uploads": false},
              "layers": [
                {"layer": "catalog", "instances": ["fixcat"]},
                {"layer": "acquisition", "instances": [\(acquisitionInstances)]}
              ]
            }
            """
        }
        for (instances, expected) in [("\"fixacq\"", true), ("", false)] {
            let body = jsonData(infoJSON(acquisitionInstances: instances))
            let server = StubServer { _ in
                StubResponse.data(
                    body,
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            defer { server.stop() }
            let client = HTTPClient(log: quietLog())
            defer { client.invalidate() }
            let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
            let api = NativeAPI(connection: connection, http: client)
            let info = try await api.systemInfo()
            #expect(info.version == ServerVersion.minimum)
            #expect(info.apiVersion == 1)
            #expect(info.hasAcquisitionSource == expected)
        }
    }

    /// Checks setup status maps the required flag and omits auth without a key.
    @Test func setupRequired() async throws {
        let server = StubServer { _ in
            StubResponse.data(
                jsonData(#"{"required":true}"#),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: nil, clientName: "c")
        let api = NativeAPI(connection: connection, http: client)
        #expect(try await api.setupRequired())
        let request = try #require(server.requests.first)
        #expect(request.path == "/api/v1/setup")
        #expect(request.header("authorization") == nil)
    }

    /// Checks the image call returns bytes, nil on 404, and sends the token.
    @Test func imageFetch() async throws {
        let bytes = Data([0x89, 0x50, 0x4E, 0x47])
        let server = StubServer { request in
            if request.path == "/music/api/v1/images/tr_1" {
                return StubResponse.data(bytes, status: 200, headers: ["Content-Type": "image/png"])
            }
            if request.path == "/music/api/v1/images/tr_missing" {
                return StubResponse.data(Data(), status: 404, headers: ["Content-Type": "application/problem+json"])
            }
            return StubResponse.data(Data(), status: 500)
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let address = URL(string: "\(server.baseURL.absoluteString)/music")!
        let connection = ServerConnection(address: address, apiKey: "k", clientName: "c")
        let api = NativeAPI(connection: connection, http: client)

        let data = try await api.image(id: "tr_1", size: 300)
        #expect(data == bytes)
        let missing = try await api.image(id: "tr_missing", size: 300)
        #expect(missing == nil)
        let first = try #require(server.requests.first)
        #expect(first.path == "/music/api/v1/images/tr_1")
        #expect(first.queryValue("size") == "300")
        #expect(first.header("authorization") == "Bearer k")
    }

    /// Checks key revocation maps 204 and 404.
    @Test func revokeKey() async throws {
        let server = StubServer { request in
            if request.path == "/api/v1/me/api-keys/ak_1" {
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            }
            return StubResponse.data(
                jsonData(#"{"type":"https://hearthsound.app/problems/not-found","title":"Not found","status":404,"code":"not-found"}"#),
                status: 404,
                headers: ["Content-Type": "application/problem+json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let api = NativeAPI(connection: connection, http: client)

        try await api.revokeKey(id: "ak_1")
        var caught: HSError?
        do {
            try await api.revokeKey(id: "ak_missing")
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .notFound)
        #expect(server.requests.map(\.method) == ["DELETE", "DELETE"])
        #expect(server.requests.map(\.path) == ["/api/v1/me/api-keys/ak_1", "/api/v1/me/api-keys/ak_missing"])
    }
}

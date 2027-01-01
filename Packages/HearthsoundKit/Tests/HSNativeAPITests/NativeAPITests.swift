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

    /// The answer the test server gave for the account's API keys.
    private static let apiKeyListJSON = """
    [{"id":"ak_01mb861z0aev5ar4r4chhwam0q","name":"test","prefix":"hs_fvwbfqtg",\
    "createdAt":1798792346634,"lastUsedAt":1798801543033}]
    """

    /// The answer the test server gave for the account's app passwords.
    private static let appPasswordListJSON = """
    [{"id":"ap_01mb8f7qweesbbrpbfk1r1dm2v","name":"Probe app","createdAt":1798801973134}]
    """

    /// The answer the test server gave for a new API key.
    private static let createdApiKeyJSON = """
    {"id":"ak_01mb8etkw4ewfvar1ck0vs3yz1","name":"Probe key","prefix":"hs_ypzonzdc",\
    "createdAt":1798801543044,"secret":"hs_ypzonzdc2jptnckz3xsqjgnwhadqrhv7erp6yqw4fddwvkmn57qa"}
    """

    /// The answer the test server gave for a new app password.
    private static let createdAppPasswordJSON = """
    {"id":"ap_01mb8f7qweesbbrpbfk1r1dm2v","name":"Probe app","createdAt":1798801973134,\
    "secret":"95s3g448snxm64reh9bw"}
    """

    /// The problem the test server gave for an empty credential name.
    private static let invalidNameProblem = """
    {"type":"https://hearthsound.app/problems/invalid-request","title":"Invalid request",\
    "status":400,"code":"invalid-request","detail":"A credential name must not be empty."}
    """

    /// The problem the test server gave for revoking a key that is gone.
    private static let notFoundProblem = """
    {"type":"https://hearthsound.app/problems/not-found","title":"Not found",\
    "status":404,"code":"not-found","detail":"The caller has no such active API key."}
    """

    /// Checks the credential lists map the server's bodies and send the bearer key.
    @Test func credentialLists() async throws {
        let server = StubServer { request in
            switch request.path {
            case "/api/v1/me/api-keys":
                return StubResponse.data(
                    jsonData(Self.apiKeyListJSON),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            case "/api/v1/me/app-passwords":
                return StubResponse.data(
                    jsonData(Self.appPasswordListJSON),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            default:
                return StubResponse.data(Data(), status: 404)
            }
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let api = NativeAPI(connection: connection, http: client)

        let keys = try await api.credentials(.apiKey)
        #expect(keys == [
            Credential(
                id: "ak_01mb861z0aev5ar4r4chhwam0q",
                name: "test",
                prefix: "hs_fvwbfqtg",
                createdAt: Date(timeIntervalSince1970: 1_798_792_346.634),
                lastUsedAt: Date(timeIntervalSince1970: 1_798_801_543.033)
            ),
        ])
        let passwords = try await api.credentials(.appPassword)
        #expect(passwords == [
            Credential(
                id: "ap_01mb8f7qweesbbrpbfk1r1dm2v",
                name: "Probe app",
                createdAt: Date(timeIntervalSince1970: 1_798_801_973.134)
            ),
        ])
        #expect(server.requests.map(\.path) == ["/api/v1/me/api-keys", "/api/v1/me/app-passwords"])
        #expect(server.requests.map(\.method) == ["GET", "GET"])
        #expect(server.requests.allSatisfy { $0.header("authorization") == "Bearer k" })
    }

    /// Checks creating a credential maps the secret and the refused name.
    @Test func createCredential() async throws {
        let server = StubServer { request in
            if request.path == "/api/v1/me/api-keys", request.method == "POST" {
                return StubResponse.data(
                    jsonData(Self.createdApiKeyJSON),
                    status: 201,
                    headers: ["Content-Type": "application/json"]
                )
            }
            if request.path == "/api/v1/me/app-passwords", request.method == "POST" {
                let sent = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]
                if (sent?["name"] as? String) == "" {
                    return StubResponse.data(
                        jsonData(Self.invalidNameProblem),
                        status: 400,
                        headers: ["Content-Type": "application/problem+json"]
                    )
                }
                return StubResponse.data(
                    jsonData(Self.createdAppPasswordJSON),
                    status: 201,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return StubResponse.data(Data(), status: 404)
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let api = NativeAPI(connection: connection, http: client)

        let key = try await api.createCredential(.apiKey, name: "Probe key")
        #expect(key.secret == "hs_ypzonzdc2jptnckz3xsqjgnwhadqrhv7erp6yqw4fddwvkmn57qa")
        #expect(key.credential == Credential(
            id: "ak_01mb8etkw4ewfvar1ck0vs3yz1",
            name: "Probe key",
            prefix: "hs_ypzonzdc",
            createdAt: Date(timeIntervalSince1970: 1_798_801_543.044)
        ))
        let password = try await api.createCredential(.appPassword, name: "Probe app")
        #expect(password.secret == "95s3g448snxm64reh9bw")
        #expect(password.credential == Credential(
            id: "ap_01mb8f7qweesbbrpbfk1r1dm2v",
            name: "Probe app",
            createdAt: Date(timeIntervalSince1970: 1_798_801_973.134)
        ))

        var caught: HSError?
        do {
            _ = try await api.createCredential(.appPassword, name: "")
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .invalid(detail: "A credential name must not be empty."))
        #expect(server.requests.map(\.path) == [
            "/api/v1/me/api-keys",
            "/api/v1/me/app-passwords",
            "/api/v1/me/app-passwords",
        ])
        let createdBody = try #require(server.requests.first?.body)
        let sent = try #require(try JSONSerialization.jsonObject(with: createdBody) as? [String: Any])
        #expect(sent["name"] as? String == "Probe key")
    }

    /// Checks revoking maps 204 for both kinds, 404 for one that is gone and 401 for a refused key.
    @Test func revokeCredential() async throws {
        let server = StubServer { request in
            switch request.path {
            case "/api/v1/me/api-keys/ak_1", "/api/v1/me/app-passwords/ap_1":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            case "/api/v1/me/api-keys/ak_refused":
                return StubResponse.data(
                    jsonData(Self.unauthenticatedProblem),
                    status: 401,
                    headers: ["Content-Type": "application/problem+json"]
                )
            default:
                return StubResponse.data(
                    jsonData(Self.notFoundProblem),
                    status: 404,
                    headers: ["Content-Type": "application/problem+json"]
                )
            }
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let api = NativeAPI(connection: connection, http: client)

        try await api.revokeCredential(.apiKey, id: "ak_1")
        try await api.revokeCredential(.appPassword, id: "ap_1")
        var caught: HSError?
        do {
            try await api.revokeCredential(.apiKey, id: "ak_missing")
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .notFound)
        var refused: HSError?
        do {
            try await api.revokeCredential(.apiKey, id: "ak_refused")
        } catch let error as HSError {
            refused = error
        }
        #expect(refused == .unauthorized)
        #expect(server.requests.map(\.method) == ["DELETE", "DELETE", "DELETE", "DELETE"])
        #expect(server.requests.map(\.path) == [
            "/api/v1/me/api-keys/ak_1",
            "/api/v1/me/app-passwords/ap_1",
            "/api/v1/me/api-keys/ak_missing",
            "/api/v1/me/api-keys/ak_refused",
        ])
    }

    /// The answer the test server gave for its services, with a browser service and an unreadable one.
    private static let providersJSON = """
    {"providers":[
      {"slug":"fixdisc","displayName":"Scrobble fixture","pluginId":"com.example.scrobble-fixture",\
      "layers":["discovery","scrobble"],"linkMethod":"config",\
      "userConfig":{\
      "schema":{"$schema":"http://json-schema.org/draft-07/schema#",\
      "properties":{"token":{"title":"Token","type":"string","writeOnly":true}},\
      "required":["token"],"type":"object"},\
      "uiSchema":{"elements":[{"scope":"#/properties/token","type":"Control"}],"type":"VerticalLayout"}},\
      "linked":true,"accountName":"fixture-user","linkedAt":1798792353760,\
      "config":{"token":"[sealed]"},"pendingScrobbles":2,"failedScrobbles":1,\
      "lastError":"The service refused the plays.",\
      "playlistSchedule":{"frequency":"daily","time":"04:00",\
      "allowedFrequencies":["hourly","daily","weekly","monthly","yearly"],"timePrecision":"hour"}},\
      {"slug":"lastfm","displayName":"Last.fm","pluginId":"com.example.lastfm","layers":["scrobble"],\
      "linkMethod":"browser","userConfig":null,"linked":false,"pendingScrobbles":0,"failedScrobbles":0},\
      {"slug":"nofields","displayName":"No UI","pluginId":"com.example.noui","layers":["scrobble"],\
      "linkMethod":"config","userConfig":{"schema":{"type":"object",\
      "properties":{"token":{"type":"string","title":"Token"}},"required":["token"]},"uiSchema":null},\
      "linked":false,"pendingScrobbles":0,"failedScrobbles":0},\
      {"displayName":"No slug","linked":false,"pendingScrobbles":0,"failedScrobbles":0}\
    ]}
    """

    /// Checks the services list maps the real body, a browser service and skips an unreadable one.
    @Test func servicesList() async throws {
        let server = StubServer { request in
            if request.path == "/api/v1/me/providers" {
                return StubResponse.data(
                    jsonData(Self.providersJSON),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return StubResponse.data(Data(), status: 404)
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let api = NativeAPI(connection: connection, http: client)

        let services = try await api.services()
        #expect(services.map(\.slug) == ["fixdisc", "lastfm", "nofields"])
        let fixture = try #require(services.first)
        #expect(fixture.name == "Scrobble fixture")
        #expect(fixture.layers == ["discovery", "scrobble"])
        #expect(fixture.isScrobbler)
        #expect(fixture.isDiscovery)
        #expect(!fixture.linksInBrowser)
        #expect(fixture.isLinked)
        #expect(fixture.accountName == "fixture-user")
        #expect(fixture.config == ["token": .string("[sealed]")])
        #expect(fixture.waitingPlays == 2)
        #expect(fixture.failedPlays == 1)
        #expect(fixture.lastError == "The service refused the plays.")
        let form = try #require(fixture.form)
        #expect(form.fields.map(\.label) == ["Token"])
        #expect(form.fields.first?.kind == .secret)
        let schedule = try #require(fixture.schedule)
        #expect(schedule.frequency == .daily)
        #expect(schedule.hour == 4)
        #expect(schedule.minute == 0)
        #expect(!schedule.picksMinute)
        #expect(schedule.allowed == ScheduleFrequency.allCases)

        let browser = try #require(services.dropFirst().first)
        #expect(browser.linksInBrowser)
        #expect(browser.form == nil)
        #expect(!browser.isLinked)
        #expect(browser.schedule == nil)
        #expect(browser.config.isEmpty)

        let generated = try #require(services.last)
        #expect(generated.form?.fields.map(\.label) == ["Token"])
        let request = try #require(server.requests.first)
        #expect(request.method == "GET")
        #expect(request.path == "/api/v1/me/providers")
        #expect(request.header("authorization") == "Bearer k")
    }

    /// Checks saving a service sends its whole configuration and maps the refusals.
    @Test func saveService() async throws {
        let calls = Counter()
        let server = StubServer { request in
            switch request.path {
            case "/api/v1/me/providers/fixdisc/config":
                if calls.next() > 1 {
                    return StubResponse.data(
                        jsonData(Self.linkRefusedProblem),
                        status: 422,
                        headers: ["Content-Type": "application/problem+json"]
                    )
                }
                return StubResponse.data(
                    jsonData(Self.savedProviderJSON),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            case "/api/v1/me/providers/gone/config":
                return StubResponse.data(
                    jsonData(Self.notFoundProblem),
                    status: 404,
                    headers: ["Content-Type": "application/problem+json"]
                )
            case "/api/v1/me/providers/quiet/config":
                return StubResponse.data(
                    jsonData(Self.linkFailedProblem),
                    status: 502,
                    headers: ["Content-Type": "application/problem+json"]
                )
            default:
                return StubResponse.data(Data(), status: 404)
            }
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let api = NativeAPI(connection: connection, http: client)

        let saved = try await api.saveService(
            slug: "fixdisc",
            config: ["token": .string("good"), "extra": .object(["x": .number(1)])]
        )
        #expect(saved.slug == "fixdisc")
        #expect(saved.accountName == "fixture-user")
        let request = try #require(server.requests.first)
        #expect(request.method == "PUT")
        let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let sent = try #require(body["config"] as? [String: Any])
        #expect(sent["token"] as? String == "good")
        #expect((sent["extra"] as? [String: Any])?["x"] as? Int == 1)

        var refused: HSError?
        do {
            _ = try await api.saveService(slug: "fixdisc", config: [:])
        } catch let error as HSError {
            refused = error
        }
        #expect(refused == .invalid(detail: "The service did not accept the token."))
        var gone: HSError?
        do {
            _ = try await api.saveService(slug: "gone", config: [:])
        } catch let error as HSError {
            gone = error
        }
        #expect(gone == .notFound)
        var quiet: HSError?
        do {
            _ = try await api.saveService(slug: "quiet", config: [:])
        } catch let error as HSError {
            quiet = error
        }
        #expect(quiet == .server(status: 502))
    }

    /// Checks the schedule body: `HH:MM` for a daily time and null for hourly.
    @Test func saveSchedule() async throws {
        let server = StubServer { request in
            if request.path == "/api/v1/me/providers/fixdisc/playlist-schedule" {
                return StubResponse.data(
                    jsonData(Self.savedProviderJSON),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return StubResponse.data(Data(), status: 404)
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let api = NativeAPI(connection: connection, http: client)

        _ = try await api.saveSchedule(slug: "fixdisc", frequency: .daily, hour: 6, minute: 0)
        _ = try await api.saveSchedule(slug: "fixdisc", frequency: .hourly, hour: 6, minute: 0)
        let requests = server.requests
        #expect(requests.map(\.method) == ["PUT", "PUT"])
        let daily = try #require(try JSONSerialization.jsonObject(with: requests[0].body) as? [String: Any])
        #expect(daily["frequency"] as? String == "daily")
        #expect(daily["time"] as? String == "06:00")
        let hourly = try #require(try JSONSerialization.jsonObject(with: requests[1].body) as? [String: Any])
        #expect(hourly["frequency"] as? String == "hourly")
        #expect(hourly["time"] is NSNull)
    }

    /// Checks disconnecting maps 204 and 404.
    @Test func disconnectService() async throws {
        let server = StubServer { request in
            if request.path == "/api/v1/me/providers/fixdisc/link" {
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            }
            return StubResponse.data(
                jsonData(Self.notFoundProblem),
                status: 404,
                headers: ["Content-Type": "application/problem+json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let api = NativeAPI(connection: connection, http: client)

        try await api.disconnectService(slug: "fixdisc")
        var gone: HSError?
        do {
            try await api.disconnectService(slug: "gone")
        } catch let error as HSError {
            gone = error
        }
        #expect(gone == .notFound)
        #expect(server.requests.map(\.method) == ["DELETE", "DELETE"])
        #expect(server.requests.map(\.path) == [
            "/api/v1/me/providers/fixdisc/link",
            "/api/v1/me/providers/gone/link",
        ])
    }

    /// The answer for a service that linked with a token.
    private static let savedProviderJSON = """
    {"slug":"fixdisc","displayName":"Scrobble fixture","pluginId":"com.example.scrobble-fixture",\
    "layers":["scrobble"],"linkMethod":"config","userConfig":null,"linked":true,\
    "accountName":"fixture-user","config":{"token":"[sealed]"},"pendingScrobbles":0,"failedScrobbles":0}
    """

    /// The problem the server answers when a service refuses the configuration.
    private static let linkRefusedProblem = """
    {"type":"https://hearthsound.app/problems/invalid-config","title":"Invalid configuration",\
    "status":422,"code":"invalid-config","detail":"The service did not accept the token."}
    """

    /// The problem the server answers when a service did not answer.
    private static let linkFailedProblem = """
    {"type":"https://hearthsound.app/problems/link-failed","title":"The service did not answer",\
    "status":502,"code":"link-failed","detail":"The service did not answer."}
    """

    /// A thread-safe count of calls.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        /// Counts one call.
        ///
        /// - Returns: The call's number, starting at one.
        func next() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
    }

    /// A thread-safe flag a stub handler can wait on.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        /// Whether the flag was raised.
        var isSet: Bool {
            lock.withLock { value }
        }

        /// Raises the flag.
        func set() {
            lock.withLock { value = true }
        }
    }

    /// A thread-safe count of requests seen at a moment.
    private final class SeenCount: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int?

        /// Records a count.
        func set(_ count: Int) {
            lock.withLock { value = count }
        }

        /// The recorded count.
        var recorded: Int? {
            lock.withLock { value }
        }
    }

    /// A thread-safe count of key creations that still fail.
    private final class RemainingFailures: @unchecked Sendable {
        private let lock = NSLock()
        private var count: Int

        /// Creates the counter.
        ///
        /// - Parameter count: How many creations fail.
        init(_ count: Int) {
            self.count = count
        }

        /// Takes one failure when one is left.
        ///
        /// - Returns: True when this creation fails.
        func takeFailure() -> Bool {
            lock.withLock {
                guard count > 0 else { return false }
                count -= 1
                return true
            }
        }
    }

    /// The stub handler of the password change tests.
    ///
    /// - Parameters:
    ///   - loginAnswer: The answer to the sign-in.
    ///   - passwordAnswer: The answer to the password change.
    ///   - keyFailures: How many key creations fail before one is created.
    ///   - logoutSleep: How long the logout answer takes, in seconds.
    /// - Returns: The handler.
    private static func passwordStub(
        loginAnswer: StubResponse? = nil,
        passwordAnswer: StubResponse? = nil,
        keyFailures: Int = 0,
        logoutSleep: TimeInterval = 0
    ) -> @Sendable (StubRequest) -> StubResponse {
        let failures = RemainingFailures(keyFailures)
        return { request in
            switch request.path {
            case "/api/v1/auth/login":
                return loginAnswer ?? StubResponse.data(
                    jsonData(loginSuccessJSON),
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "hs_session=sess123; Path=/; HttpOnly",
                    ]
                )
            case "/api/v1/me/password":
                return passwordAnswer ?? StubResponse(status: 204, headers: [:], body: .data(Data()))
            case "/api/v1/me/api-keys":
                if failures.takeFailure() {
                    return StubResponse(status: 500, headers: [:], body: .data(Data("{}".utf8)))
                }
                return StubResponse.data(
                    jsonData(createdKeyJSON),
                    status: 201,
                    headers: ["Content-Type": "application/json"]
                )
            case "/api/v1/auth/logout":
                if logoutSleep > 0 {
                    Thread.sleep(forTimeInterval: logoutSleep)
                }
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            default:
                return StubResponse(status: 404, headers: [:], body: .data(Data("{}".utf8)))
            }
        }
    }

    /// Waits until the stub server has seen a request to a path, for up to three seconds.
    ///
    /// - Parameters:
    ///   - server: The stub server.
    ///   - path: The request path.
    /// - Returns: True when the request arrived.
    private static func waitForRequest(_ server: StubServer, path: String) async -> Bool {
        for _ in 0..<300 {
            if server.requests.contains(where: { $0.path == path }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return server.requests.contains(where: { $0.path == path })
    }

    /// The wrong password problem the server answers with a 403.
    private static let wrongPasswordProblem = """
    {
      "type": "https://hearthsound.app/problems/wrong-password",
      "title": "Wrong password",
      "status": 403,
      "code": "wrong-password",
      "detail": "The current password is not correct."
    }
    """

    /// The wrong credentials problem the server answers with a 401.
    private static let unauthenticatedProblem = """
    {
      "type": "https://hearthsound.app/problems/unauthenticated",
      "title": "Unauthenticated",
      "status": 401,
      "code": "unauthenticated"
    }
    """

    /// Checks a password change's request order, the hook, the body and the logout.
    @Test func changePasswordOrderAndHeaders() async throws {
        let server = StubServer(handler: Self.passwordStub())
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let service = SignInService(http: client)
        let seen = SeenCount()
        let result = try await service.changePassword(
            address: server.baseURL,
            username: "admin",
            current: "old-one-1",
            new: "new-one-22",
            keyName: "Hearthsound on iPhone",
            willChange: { seen.set(server.requests.count) }
        )
        #expect(result.0.id == "us_1")
        #expect(result.key == "hs_secret_value")
        #expect(result.keyID == "ak_1")
        #expect(seen.recorded == 1, "willChange did not run between the sign-in and the password change")
        let loggedOut = await Self.waitForRequest(server, path: "/api/v1/auth/logout")
        #expect(loggedOut, "the temporary web session was not logged out")

        let requests = server.requests
        #expect(requests.map(\.path) == [
            "/api/v1/auth/login",
            "/api/v1/me/password",
            "/api/v1/me/api-keys",
            "/api/v1/auth/logout",
        ])
        let change = requests[1]
        #expect(change.method == "POST")
        #expect(change.header("cookie") == "hs_session=sess123")
        #expect(change.header("x-hearthsound-csrf") == "csrf123")
        let body = try #require(change.bodyString)
        #expect(body.contains("\"currentPassword\":\"old-one-1\""))
        #expect(body.contains("\"newPassword\":\"new-one-22\""))
        let create = requests[2]
        #expect(create.header("cookie") == "hs_session=sess123")
        #expect(create.header("x-hearthsound-csrf") == "csrf123")
        let logout = requests[3]
        #expect(logout.header("cookie") == "hs_session=sess123")
        #expect(logout.header("x-hearthsound-csrf") == "csrf123")
    }

    /// Checks a refused sign-in is a wrong password, with nothing changed and no logout.
    @Test func changePasswordRefusedSignIn() async throws {
        let server = StubServer(handler: Self.passwordStub(
            loginAnswer: StubResponse.data(
                jsonData(Self.unauthenticatedProblem),
                status: 401,
                headers: ["Content-Type": "application/problem+json"]
            )
        ))
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let service = SignInService(http: client)
        let seen = SeenCount()
        var caught: PasswordChangeError?
        do {
            _ = try await service.changePassword(
                address: server.baseURL,
                username: "admin",
                current: "wrong",
                new: "new-one-22",
                keyName: "Hearthsound on iPhone",
                willChange: { seen.set(server.requests.count) }
            )
        } catch let error as PasswordChangeError {
            caught = error
        }
        #expect(caught == .wrongPassword)
        #expect(seen.recorded == nil, "willChange ran although the sign-in was refused")
        #expect(server.requests.map(\.path) == ["/api/v1/auth/login"])
    }

    /// Checks a wrong current password at the change is refused, logs the session out and creates no key.
    @Test func changePasswordRefusedByServer() async throws {
        let server = StubServer(handler: Self.passwordStub(
            passwordAnswer: StubResponse.data(
                jsonData(Self.wrongPasswordProblem),
                status: 403,
                headers: ["Content-Type": "application/problem+json"]
            )
        ))
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let service = SignInService(http: client)
        var caught: PasswordChangeError?
        do {
            _ = try await service.changePassword(
                address: server.baseURL,
                username: "admin",
                current: "old-one-1",
                new: "new-one-22",
                keyName: "Hearthsound on iPhone",
                willChange: {}
            )
        } catch let error as PasswordChangeError {
            caught = error
        }
        #expect(caught == .wrongPassword)
        #expect(server.requests.map(\.path) == [
            "/api/v1/auth/login",
            "/api/v1/me/password",
            "/api/v1/auth/logout",
        ])
    }

    /// Checks a server failure at the change keeps the error and still logs the session out.
    @Test func changePasswordServerError() async throws {
        let server = StubServer(handler: Self.passwordStub(
            passwordAnswer: StubResponse(status: 500, headers: [:], body: .data(Data("{}".utf8)))
        ))
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let service = SignInService(http: client)
        var caught: PasswordChangeError?
        do {
            _ = try await service.changePassword(
                address: server.baseURL,
                username: "admin",
                current: "old-one-1",
                new: "new-one-22",
                keyName: "Hearthsound on iPhone",
                willChange: {}
            )
        } catch let error as PasswordChangeError {
            caught = error
        }
        #expect(caught == .notChanged(.server(status: 500)))
        #expect(server.requests.map(\.path) == [
            "/api/v1/auth/login",
            "/api/v1/me/password",
            "/api/v1/auth/logout",
        ])
    }

    /// Checks a key that cannot be created twice is a change without a key, still logged out.
    @Test func changePasswordWithoutKey() async throws {
        let server = StubServer(handler: Self.passwordStub(keyFailures: 2))
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let service = SignInService(http: client)
        var caught: PasswordChangeError?
        do {
            _ = try await service.changePassword(
                address: server.baseURL,
                username: "admin",
                current: "old-one-1",
                new: "new-one-22",
                keyName: "Hearthsound on iPhone",
                willChange: {}
            )
        } catch let error as PasswordChangeError {
            caught = error
        }
        #expect(caught == .changedWithoutKey)
        #expect(server.requests.map(\.path) == [
            "/api/v1/auth/login",
            "/api/v1/me/password",
            "/api/v1/me/api-keys",
            "/api/v1/me/api-keys",
            "/api/v1/auth/logout",
        ])
    }

    /// Checks the second key creation is tried when the first fails only once.
    @Test func changePasswordRetriesKeyCreationOnce() async throws {
        let server = StubServer(handler: Self.passwordStub(keyFailures: 1))
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let service = SignInService(http: client)
        let result = try await service.changePassword(
            address: server.baseURL,
            username: "admin",
            current: "old-one-1",
            new: "new-one-22",
            keyName: "Hearthsound on iPhone",
            willChange: {}
        )
        #expect(result.key == "hs_secret_value")
        let loggedOut = await Self.waitForRequest(server, path: "/api/v1/auth/logout")
        #expect(loggedOut, "the temporary web session was not logged out")
        #expect(server.requests.map(\.path) == [
            "/api/v1/auth/login",
            "/api/v1/me/password",
            "/api/v1/me/api-keys",
            "/api/v1/me/api-keys",
            "/api/v1/auth/logout",
        ])
    }

    /// Checks the new key comes back while the logout answer is still held up by the server.
    @Test func changePasswordDoesNotWaitForLogout() async throws {
        let released = Flag()
        let server = StubServer(handler: { request in
            if request.path == "/api/v1/auth/logout" {
                var waited = 0.0
                while !released.isSet, waited < 30 {
                    Thread.sleep(forTimeInterval: 0.02)
                    waited += 0.02
                }
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            }
            return Self.passwordStub()(request)
        })
        defer {
            released.set()
            server.stop()
        }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let service = SignInService(http: client)
        let call = Task {
            try await service.changePassword(
                address: server.baseURL,
                username: "admin",
                current: "old-one-1",
                new: "new-one-22",
                keyName: "Hearthsound on iPhone",
                willChange: {}
            )
        }
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                _ = try? await call.value
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        released.set()
        #expect(finished, "the change waited for the logout answer")
        let result = try await call.value
        #expect(result.key == "hs_secret_value")
        let loggedOut = await Self.waitForRequest(server, path: "/api/v1/auth/logout")
        #expect(loggedOut, "the temporary web session was not logged out")
    }
}

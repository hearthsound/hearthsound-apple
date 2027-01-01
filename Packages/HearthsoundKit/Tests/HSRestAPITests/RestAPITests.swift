// SPDX-License-Identifier: MPL-2.0
// RestAPITests: envelope decoding, form requests, availability, acquisition,
// song, stream, identify and server info mapping against a stub server.
import Foundation
import HSModel
import HSRestAPI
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

private let pingOKJSON = """
{"subsonic-response":{"status":"ok","version":"1.16.1","type":"hearthsound","serverVersion":"0.7.2","openSubsonic":true}}
"""

@Suite("HSRestAPI")
struct RestAPITests {
    /// Checks every failed Subsonic envelope code mapping.
    @Test func failedEnvelopeMapping() async throws {
        struct Case {
            let error: String
            let expected: HSError
        }
        let cases: [Case] = [
            Case(error: #"{"code":40,"message":"Wrong username or password"}"#, expected: .unauthorized),
            Case(error: #"{"code":44,"message":"Invalid API key"}"#, expected: .unauthorized),
            Case(
                error: #"{"code":50,"message":"Not authorized","hearthsoundReason":"quota-exceeded"}"#,
                expected: .forbidden(reason: "quota-exceeded")
            ),
            Case(error: #"{"code":50,"message":"Not authorized"}"#, expected: .forbidden(reason: nil)),
            Case(error: #"{"code":70,"message":"Not found"}"#, expected: .notFound),
            Case(error: #"{"code":10,"message":"Missing id"}"#, expected: .invalid(detail: "Missing id")),
            Case(error: #"{"code":0,"message":"Generic"}"#, expected: .server(status: 0)),
        ]
        for testCase in cases {
            let body = jsonData("""
            {"subsonic-response":{"status":"failed","version":"1.16.1","error":\(testCase.error)}}
            """)
            let server = StubServer { _ in
                StubResponse.data(body, status: 200, headers: ["Content-Type": "application/json"])
            }
            defer { server.stop() }
            let client = HTTPClient(log: quietLog())
            defer { client.invalidate() }
            let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
            let rest = RestClient(connection: connection, http: client)
            var caught: HSError?
            do {
                try await rest.ping()
            } catch let error as HSError {
                caught = error
            }
            #expect(caught == testCase.expected, "error body \(testCase.error)")
        }
    }

    /// Checks the form body holds the key while the URL, path and log do not,
    /// and that the path prefix is kept.
    @Test func formBodyHoldsKey() async throws {
        let capture = LogCapture()
        let server = StubServer { _ in
            StubResponse.data(jsonData(pingOKJSON), status: 200, headers: ["Content-Type": "application/json"])
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, message in capture.append(message) })
        defer { client.invalidate() }
        let address = URL(string: "\(server.baseURL.absoluteString)/music")!
        let connection = ServerConnection(address: address, apiKey: "hs_secret_canary", clientName: "hearthsound-ios-test")
        let rest = RestClient(connection: connection, http: client)
        try await rest.ping()

        let request = try #require(server.requests.first)
        #expect(request.method == "POST")
        #expect(request.path == "/music/rest/ping")
        #expect(!request.target.contains("hs_secret_canary"))
        #expect(request.queryValue("apiKey") == nil)
        #expect(request.header("content-type") == "application/x-www-form-urlencoded")
        let form = Dictionary(request.formValues.map { ($0.name, $0.value) }, uniquingKeysWith: { _, new in new })
        #expect(form["apiKey"] == "hs_secret_canary")
        #expect(form["f"] == "json")
        #expect(form["v"] == "1.16.1")
        #expect(form["c"] == "hearthsound-ios-test")
        #expect(form["hearthsound"] == "1")

        let lines = capture.messages
        #expect(!lines.isEmpty)
        for line in lines {
            #expect(!line.contains("hs_secret_canary"))
        }
    }

    /// Checks missing lists and members are tolerated.
    @Test func missingListsAreTolerated() async throws {
        let server = StubServer { request in
            if request.path.hasSuffix("/hsGetAvailability") {
                return StubResponse.data(
                    jsonData(#"{"subsonic-response":{"status":"ok"}}"#),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return StubResponse.data(
                jsonData(#"{"subsonic-response":{"status":"ok","acquisitions":{}}}"#),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let rest = RestClient(connection: connection, http: client)

        let entries = try await rest.availability(ids: ["tr_1", "tr_2"])
        #expect(entries.isEmpty)
        let acquired = try await rest.acquire(id: "tr_1", priority: .play, retry: false)
        #expect(acquired == nil)
        #expect(try await rest.availability(ids: []).isEmpty)
    }

    /// Checks availability entries map every field and repeat the id parameter.
    @Test func availabilityMapping() async throws {
        let server = StubServer { _ in
            StubResponse.data(
                jsonData("""
                {"subsonic-response":{"status":"ok","availabilities":{"availability":[
                  {"id":"tr_1","state":"acquiring","inLibrary":true,"acquisitionId":"ac_1","percent":42,
                   "fastStart":true,"progressive":true,"awaitingSource":true,"parkReason":"source-unavailable"},
                  {"id":"tr_2","state":"remote"}
                ]}}}
                """),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let rest = RestClient(connection: connection, http: client)

        let entries = try await rest.availability(ids: ["tr_1", "tr_2"])
        #expect(entries.count == 2)
        let first = entries[0]
        #expect(first.id == "tr_1")
        #expect(first.state == .acquiring)
        #expect(first.inLibrary)
        #expect(first.acquisitionID == "ac_1")
        #expect(first.percent == 42)
        #expect(first.fastStart)
        #expect(first.progressive)
        #expect(first.awaitingSource)
        #expect(first.parkReason == .sourceUnavailable)
        let second = entries[1]
        #expect(second.id == "tr_2")
        #expect(second.state == .remote)
        #expect(!second.inLibrary)
        #expect(second.acquisitionID == nil)
        #expect(second.percent == nil)
        #expect(!second.fastStart)
        #expect(!second.progressive)
        #expect(!second.awaitingSource)
        #expect(second.parkReason == nil)

        let request = try #require(server.requests.first)
        let ids = request.formValues.filter { $0.name == "id" }.map(\.value)
        #expect(ids == ["tr_1", "tr_2"])
    }

    /// Checks the acquisition row is chosen by target id, else the first.
    @Test func acquireMapping() async throws {
        let rows = """
        {"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[
          {"id":"ac_first","targetId":"tr_other","state":"failed","failureReason":"no-candidates","failureDetail":"Nothing found"},
          {"id":"ac_match","targetId":"tr_1","state":"downloading","percent":42,"progressive":true,"fastStart":true,
           "awaitingSource":true,"parkReason":"no-source"}
        ]}}}
        """
        let single = """
        {"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[
          {"id":"ac_first","targetId":"tr_other","state":"failed","failureReason":"no-candidates","failureDetail":"Nothing found"}
        ]}}}
        """
        let bodyCopy = rows
        let singleCopy = single
        let server = StubServer { request in
            let isRetry = request.formValues.contains { $0.name == "retry" && $0.value == "1" }
            return StubResponse.data(
                jsonData(isRetry ? singleCopy : bodyCopy),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let rest = RestClient(connection: connection, http: client)

        let matched = try #require(try await rest.acquire(id: "tr_1", priority: .play, retry: false))
        #expect(matched.id == "ac_match")
        #expect(matched.targetID == "tr_1")
        #expect(matched.state == .downloading)
        #expect(matched.percent == 42)
        #expect(matched.progressive)
        #expect(matched.fastStart)
        #expect(matched.awaitingSource)
        #expect(matched.parkReason == .noSource)

        let fallback = try #require(try await rest.acquire(id: "tr_1", priority: .play, retry: true))
        #expect(fallback.id == "ac_first")
        #expect(fallback.state == .failed)
        #expect(fallback.failureReason == .noCandidates)
        #expect(fallback.failureDetail == "Nothing found")

        let firstRequest = try #require(server.requests.first)
        #expect(firstRequest.formValues.contains { $0.name == "priority" && $0.value == "play" })
        #expect(!firstRequest.formValues.contains { $0.name == "retry" })
        let secondRequest = try #require(server.requests.last)
        #expect(secondRequest.formValues.contains { $0.name == "retry" && $0.value == "1" })
    }

    /// Checks a batch acquire sends every id and the background priority.
    @Test func acquireBatchRequest() async throws {
        let body = """
        {"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[
          {"id":"ac_1","targetId":"tr_1","state":"queued"},
          {"id":"ac_2","targetId":"tr_2","state":"searching","percent":5}
        ]}}}
        """
        let server = StubServer { _ in
            StubResponse.data(jsonData(body), status: 200, headers: ["Content-Type": "application/json"])
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let rest = RestClient(connection: connection, http: client)

        let rows = try await rest.acquire(ids: ["tr_1", "tr_2"], priority: .background)
        #expect(rows.map(\.targetID) == ["tr_1", "tr_2"])
        #expect(rows.map(\.state) == [.queued, .searching])
        #expect(rows[1].percent == 5)
        let request = try #require(server.requests.first)
        #expect(request.formValues.filter { $0.name == "id" }.map(\.value) == ["tr_1", "tr_2"])
        #expect(request.formValues.contains { $0.name == "priority" && $0.value == "background" })

        let empty = try await rest.acquire(ids: [], priority: .background)
        #expect(empty.isEmpty)
        #expect(server.requests.count == 1)
    }

    /// Checks the stored-file mapping, including the empty content type case.
    @Test func songMapping() async throws {
        let withFile = """
        {"subsonic-response":{"status":"ok","song":{
          "id":"tr_1","title":"Fixture Song 1","album":null,"artist":"Fixture Artist",
          "contentType":"audio/flac","suffix":"flac","size":123456,"duration":180,
          "hearthsound":{"availability":"local","inLibrary":true,"quality":{
            "format":"flac","bitrateKbps":900,"sampleRate":44100,"bitDepth":16,"lossless":true
          }}
        }}}
        """
        let withoutFile = """
        {"subsonic-response":{"status":"ok","song":{
          "id":"tr_2","title":"Fixture Song 2","album":null,"duration":0,
          "contentType":"","suffix":"","size":0,"hearthsound":{"availability":"remote","inLibrary":false}
        }}}
        """
        let server = StubServer { request in
            let id = request.formValues.first { $0.name == "id" }?.value
            let body: String
            if id == "tr_1" {
                body = withFile
            } else if id == "tr_2" {
                body = withoutFile
            } else {
                body = "{\"subsonic-response\":{\"status\":\"ok\"}}"
            }
            return StubResponse.data(
                jsonData(body),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let rest = RestClient(connection: connection, http: client)

        let lookup = try #require(try await rest.song(id: "tr_1"))
        #expect(lookup.song.id == "tr_1")
        #expect(lookup.song.title == "Fixture Song 1")
        #expect(lookup.song.albumTitle == nil)
        #expect(lookup.song.availability == .local)
        #expect(lookup.song.inLibrary)
        let file = try #require(lookup.file)
        #expect(file.contentType == "audio/flac")
        #expect(file.suffix == "flac")
        #expect(file.size == 123456)
        #expect(file.duration == 180)
        #expect(file.quality == Quality(
            format: "flac",
            bitrateKbps: 900,
            sampleRate: 44100,
            bitDepth: 16,
            lossless: true
        ))
        let noFile = try #require(try await rest.song(id: "tr_2"))
        #expect(noFile.file == nil)
        #expect(noFile.song.id == "tr_2")
        #expect(noFile.song.availability == .remote)
        #expect(!noFile.song.inLibrary)
        let unknown = try await rest.song(id: "tr_missing")
        #expect(unknown == nil)
    }

    /// Checks the song lookup against a `getSong` body as the test server sends it.
    @Test func songLookupFromTheTestServer() async throws {
        let body = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","song":{
          "id":"tr_01mb2pwndpe6gbpkksmxzp6hjm","title":"Tone flac","album":"Formats","artist":"Test Tones",
          "artists":[{"id":"ar_01mb2pwndmencahqp577nfbc8h","name":"Test Tones","hearthsound":{"availability":"local","inLibrary":true,"disliked":false}}],
          "albumId":"al_01mb2pwndmencahqp57b8av5hc","duration":30,"contentType":"audio/flac","suffix":"flac","size":23738,
          "channelCount":1,"explicitStatus":"","starred":"2026-12-30T05:31:13.541Z","userRating":null,
          "hearthsound":{"availability":"local","inLibrary":true,"disliked":false,
            "quality":{"format":"flac","bitrateKbps":4,"sampleRate":44100,"bitDepth":16,"lossless":true}}
        }}}
        """
        let server = StubServer { _ in
            StubResponse.data(
                Data(body.utf8),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let lookup = try #require(try await rest.song(id: "tr_01mb2pwndpe6gbpkksmxzp6hjm"))
        #expect(lookup.song.title == "Tone flac")
        #expect(lookup.song.artistLine == "Test Tones")
        #expect(lookup.song.albumID == "al_01mb2pwndmencahqp57b8av5hc")
        #expect(lookup.song.albumTitle == "Formats")
        #expect(lookup.song.duration == 30)
        #expect(lookup.song.availability == .local)
        #expect(lookup.song.inLibrary)
        #expect(lookup.song.feedback.isLiked)
        let file = try #require(lookup.file)
        #expect(file.contentType == "audio/flac")
        #expect(file.suffix == "flac")
        #expect(file.size == 23738)
        #expect(file.channels == 1)
        #expect(file.quality?.bitrateKbps == 4)
        #expect(file.quality?.sampleRate == 44100)
        #expect(file.quality?.bitDepth == 16)
        #expect(file.quality?.lossless == true)
    }

    /// Checks stream request parameters for each delivery form.
    @Test func streamRequestParameters() throws {
        let address = try #require(URL(string: "https://music.example.com/music"))
        let connection = ServerConnection(address: address, apiKey: "hs_key", clientName: "hearthsound-ios-test")
        let rest = RestClient(connection: connection, http: HTTPClient(log: quietLog()))

        func items(_ request: URLRequest) throws -> [String: String] {
            let url = try #require(request.url)
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            var map: [String: String] = [:]
            for item in components.queryItems ?? [] {
                map[item.name] = item.value ?? ""
            }
            return map
        }

        let raw = rest.streamRequest(id: "tr_1", delivery: .raw)
        #expect(raw.httpMethod == "GET")
        #expect(raw.url?.path == "/music/rest/stream")
        let rawItems = try items(raw)
        #expect(rawItems["id"] == "tr_1")
        #expect(rawItems["format"] == "raw")
        #expect(rawItems["apiKey"] == "hs_key")
        #expect(rawItems["timeOffset"] == nil)
        #expect(rawItems["hearthsound"] == "1")

        let transcodeZero = rest.streamRequest(id: "tr_1", delivery: .transcode, offset: 0)
        let zeroItems = try items(transcodeZero)
        #expect(zeroItems["format"] == "opus")
        #expect(zeroItems["maxBitRate"] == "256")
        #expect(zeroItems["timeOffset"] == nil)

        let transcodeOffset = rest.streamRequest(id: "tr_1", delivery: .transcode, offset: 1.5)
        let offsetItems = try items(transcodeOffset)
        #expect(offsetItems["timeOffset"] == "1.500")
        #expect(offsetItems["format"] == "opus")

        let growing = rest.streamRequest(id: "tr_1", delivery: .growing, offset: 30)
        let growingItems = try items(growing)
        #expect(growingItems["format"] == "opus")
        #expect(growingItems["maxBitRate"] == "256")
        #expect(growingItems["hsHandoff"] == "client")
        #expect(growingItems["hearthsound"] == "1")
        #expect(growingItems["timeOffset"] == nil)
    }

    /// Checks server info maps layers and features.
    @Test func serverInfoMapping() async throws {
        let server = StubServer { _ in
            StubResponse.data(
                jsonData("""
                {"subsonic-response":{"status":"ok","serverInfo":{
                  "pendingMode":"fast","catalogEnabled":true,"acquisitionEnabled":true,
                  "layers":{"layer":[{"name":"catalog","instances":{"instance":["fixcat"]}},
                                      {"name":"acquisition","instances":{"instance":["fixacq"]}}]},
                  "features":["vendor-v1","prefetch"]
                }}}
                """),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        let rest = RestClient(connection: connection, http: client)
        let info = try await rest.serverInfo()
        #expect(info.pendingMode == "fast")
        #expect(info.catalogEnabled)
        #expect(info.acquisitionEnabled)
        #expect(info.layers == [
            ServerCapabilities.Layer(name: "catalog", instances: ["fixcat"]),
            ServerCapabilities.Layer(name: "acquisition", instances: ["fixacq"]),
        ])
        #expect(info.features == ["vendor-v1", "prefetch"])
    }

    /// Checks identify sends an unauthenticated GET and reads type and version.
    @Test func identifyUnauthenticated() async throws {
        let server = StubServer { _ in
            StubResponse.data(
                jsonData("""
                {"subsonic-response":{"status":"ok","version":"1.16.1","type":"hearthsound","serverVersion":"0.7.2","openSubsonic":true,
                 "openSubsonicExtensions":{"openSubsonicExtension":[{"name":"hearthsound","versions":[1]}]}}}
                """),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }
        let identified = try await RestClient.identifyDetailed(address: server.baseURL, http: client)
        #expect(identified.type == "hearthsound")
        #expect(identified.version == "0.7.2")
        let request = try #require(server.requests.first)
        #expect(request.method == "GET")
        #expect(request.path == "/rest/getOpenSubsonicExtensions")
        #expect(request.queryValue("apiKey") == nil)
        #expect(request.header("authorization") == nil)
    }

    /// Checks HTTP failure statuses map like the native API for media and REST.
    @Test func httpFailureMapping() async throws {
        struct Case {
            let status: Int
            let headers: [String: String]
            let body: String
            let expected: HSError
        }
        let cases: [Case] = [
            Case(status: 401, headers: [:], body: "", expected: .unauthorized),
            Case(
                status: 403,
                headers: ["Content-Type": "application/problem+json"],
                body: #"{"code":"permission-denied","detail":"No"}"#,
                expected: .forbidden(reason: "permission-denied")
            ),
            Case(status: 404, headers: [:], body: "", expected: .notFound),
            Case(
                status: 503,
                headers: ["Retry-After": "10"],
                body: "",
                expected: .unavailable(after: 10)
            ),
            Case(
                status: 429,
                headers: ["Retry-After": "3"],
                body: "",
                expected: .rateLimited(after: 3)
            ),
        ]
        for testCase in cases {
            let body = Data(testCase.body.utf8)
            let headers = testCase.headers
            let status = testCase.status
            let server = StubServer { _ in
                StubResponse(status: status, headers: headers, body: .data(body))
            }
            defer { server.stop() }
            let client = HTTPClient(log: quietLog())
            defer { client.invalidate() }
            let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
            let rest = RestClient(connection: connection, http: client)
            var caught: HSError?
            do {
                _ = try await rest.song(id: "tr_1")
            } catch let error as HSError {
                caught = error
            }
            #expect(caught == testCase.expected, "status \(testCase.status)")
        }
    }
}

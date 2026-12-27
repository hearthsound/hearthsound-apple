// SPDX-License-Identifier: MPL-2.0
// HSTransportTests: address and request building, streaming, cancellation,
// truncation, redirects and log redaction against a stub server.
import Foundation
import HSTestSupport
import HSTransport
import HSModel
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

@Suite("HSTransport")
struct HSTransportTests {
    /// Checks that a chunk arrives before the response body ends.
    @Test func chunkedDeliveryArrivesBeforeTheEnd() async throws {
        let server = StubServer { _ in
            StubResponse(status: 200, headers: ["Content-Type": "application/octet-stream"], body: .chunks([
                .init(Data("first".utf8), delay: .zero),
                .init(Data("second".utf8), delay: .seconds(3)),
            ]))
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }

        let request = URLRequest(url: server.baseURL.appendingPathComponent("stream"))
        let clock = ContinuousClock()
        let started = clock.now
        let stream = try await client.stream(for: request)
        var iterator = stream.chunks.makeAsyncIterator()
        let first = try await iterator.next()
        let firstElapsed = started.duration(to: clock.now)
        let second = try await iterator.next()
        let totalElapsed = started.duration(to: clock.now)
        let end = try await iterator.next()

        #expect(stream.response.statusCode == 200)
        #expect(first == Data("first".utf8))
        #expect(second == Data("second".utf8))
        #expect(end == nil)
        #expect(firstElapsed < .milliseconds(2500))
        #expect(totalElapsed >= .milliseconds(2900))
    }

    /// Checks that requests on an invalidated client fail instead of crashing.
    @Test func requestsAfterInvalidateAreCancelled() async throws {
        let client = HTTPClient(log: quietLog())
        client.invalidate()
        let request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:9/")))
        await #expect(throws: HSError.cancelled) { _ = try await client.data(for: request) }
        await #expect(throws: HSError.cancelled) { _ = try await client.stream(for: request) }
    }

    /// Checks that cancelling a stream ends it with `HSError.cancelled`.
    @Test func cancellingAStreamFailsWithCancelled() async throws {
        let chunks = (0..<10).map { index in
            StubResponse.Chunk(Data("chunk-\(index)".utf8), delay: .milliseconds(300))
        }
        let server = StubServer { _ in
            StubResponse(
                status: 200,
                headers: ["Content-Type": "application/octet-stream"],
                body: .chunks(chunks)
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }

        let request = URLRequest(url: server.baseURL.appendingPathComponent("slow"))
        let stream = try await client.stream(for: request)
        var iterator = stream.chunks.makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first == Data("chunk-0".utf8))
        stream.cancel()

        var caught: HSError?
        do {
            while try await iterator.next() != nil {}
        } catch let error as HSError {
            caught = error
        }
        #expect(caught == .cancelled)
    }

    /// Checks that a body that ends before its declared length fails.
    @Test func truncatedBodyFails() async throws {
        let server = StubServer { _ in
            StubResponse(status: 200, body: .truncated(Data("abc".utf8), declared: 10))
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }

        let request = URLRequest(url: server.baseURL.appendingPathComponent("short"))
        var caught: HSError?
        do {
            _ = try await client.data(for: request)
        } catch let error as HSError {
            caught = error
        }
        #expect(caught != nil)
    }

    /// Checks that a same-origin redirect is followed.
    @Test func sameOriginRedirectIsFollowed() async throws {
        let server = StubServer { request in
            if request.path == "/start" {
                return StubResponse(status: 302, headers: ["Location": "/finish"], body: .data(Data()))
            }
            return StubResponse.data(Data("done".utf8))
        }
        defer { server.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }

        let request = URLRequest(url: server.baseURL.appendingPathComponent("start"))
        let (data, response) = try await client.data(for: request)
        #expect(response.statusCode == 200)
        #expect(data == Data("done".utf8))
        #expect(server.requests.map(\.path) == ["/start", "/finish"])
    }

    /// Checks that a redirect to another port is not followed.
    @Test func crossOriginRedirectIsNotFollowed() async throws {
        let other = StubServer { _ in
            StubResponse.data(Data("other".utf8))
        }
        defer { other.stop() }
        let first = StubServer { _ in
            StubResponse(
                status: 302,
                headers: ["Location": other.baseURL.appendingPathComponent("elsewhere").absoluteString],
                body: .data(Data())
            )
        }
        defer { first.stop() }
        let client = HTTPClient(log: quietLog())
        defer { client.invalidate() }

        let request = URLRequest(url: first.baseURL.appendingPathComponent("go"))
        let (_, response) = try await client.data(for: request)
        #expect(response.statusCode == 302)
        #expect(first.requests.count == 1)
        #expect(other.requests.isEmpty)
    }

    /// Checks that request builders attach the key to the header or body, not
    /// the rest URL, keep the path prefix, and that no log line holds the key.
    @Test func redactionHidesKeyInAllRequestTypes() async throws {
        let server = StubServer { _ in
            StubResponse.data(Data("ok".utf8))
        }
        defer { server.stop() }
        let capture = LogCapture()
        let client = HTTPClient(log: HSLog { _, message in capture.append(message) })
        defer { client.invalidate() }

        let address = URL(string: "\(server.baseURL.absoluteString)/music")!
        let connection = ServerConnection(
            address: address,
            apiKey: "hs_secret_canary",
            clientName: "hearthsound-ios-test"
        )

        _ = try await client.data(for: connection.native("session"))
        _ = try await client.data(for: connection.rest("ping", [("extra", "1")]))
        _ = try await client.data(for: connection.media("stream", [
            ("id", "tr_1"),
            ("format", "raw"),
        ]))

        #expect(server.requests.count == 3)
        let nativeRequest = try #require(server.requests.first { $0.path.hasSuffix("/api/v1/session") })
        #expect(nativeRequest.path == "/music/api/v1/session")
        #expect(nativeRequest.header("authorization") == "Bearer hs_secret_canary")
        #expect(nativeRequest.queryValue("apiKey") == nil)

        let restRequest = try #require(server.requests.first { $0.path.hasSuffix("/rest/ping") })
        #expect(restRequest.path == "/music/rest/ping")
        #expect(restRequest.method == "POST")
        #expect(restRequest.queryValue("apiKey") == nil)
        #expect(!restRequest.target.contains("hs_secret_canary"))
        let form = Dictionary(restRequest.formValues.map { ($0.name, $0.value) }, uniquingKeysWith: { _, new in new })
        #expect(form["apiKey"] == "hs_secret_canary")
        #expect(form["f"] == "json")
        #expect(form["v"] == "1.16.1")
        #expect(form["c"] == "hearthsound-ios-test")
        #expect(form["hearthsound"] == "1")
        #expect(form["extra"] == "1")

        let mediaRequest = try #require(server.requests.first { $0.path.hasSuffix("/rest/stream") })
        #expect(mediaRequest.path == "/music/rest/stream")
        #expect(mediaRequest.method == "GET")
        #expect(mediaRequest.queryValue("apiKey") == "hs_secret_canary")
        #expect(mediaRequest.queryValue("format") == "raw")
        #expect(mediaRequest.queryValue("id") == "tr_1")
        #expect(mediaRequest.header("authorization") == nil)

        let lines = capture.messages
        #expect(lines.count >= 3)
        for line in lines {
            #expect(!line.contains("hs_secret_canary"), "log line leaked the key: \(line)")
        }
    }

    /// Checks redaction of user info and the other sensitive query names.
    @Test func redactedURLDescription() throws {
        let url = try #require(URL(
            string: "https://user:pass@host:8443/a?apiKey=one&APIKEY=two&t=three&s=four&p=five&ticket=six&token=seven&keep=eight"
        ))
        let text = RedactedURL(url).description
        #expect(!text.contains("user"))
        #expect(!text.contains("pass"))
        for secret in ["one", "two", "three", "four", "five", "six", "seven"] {
            #expect(!text.contains(secret), "\(secret) leaked in \(text)")
        }
        #expect(text.contains("keep=eight"))
        #expect(text.contains("host:8443/a"))
    }

    /// Checks the pin lookup uses host and effective port.
    @Test func trustPolicyPins() throws {
        let policy = TrustPolicy()
        let address = try #require(URL(string: "https://Music.Example.com/music"))
        policy.setPin("ABC123", for: address)
        #expect(policy.pin(host: "music.example.com", port: 443) == "abc123")
        #expect(policy.pin(host: "music.example.com", port: 8443) == nil)
        let other = try #require(URL(string: "https://music.example.com:8443"))
        policy.setPin("def456", for: other)
        #expect(policy.pin(host: "music.example.com", port: 8443) == "def456")
        policy.removePin(host: "music.example.com", port: 443)
        #expect(policy.pin(host: "music.example.com", port: 443) == nil)
    }
}

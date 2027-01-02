// SPDX-License-Identifier: MPL-2.0
// ProbeTests: candidate order, bare LAN fallback to HTTP, certificate stop,
// redirects, version checks and local network denial.
import Foundation
import HSModel
import HSRestAPI
import HSScreens
import HSTestSupport
import HSTransport
import Testing

@Suite("ServerProbe")
struct ProbeTests {
    /// Checks a bare LAN address tries https first and ends on http.
    @Test func bareLANAddressEndsOnHTTP() async throws {
        let server = StubServer { request in
            switch request.path {
            case "/api/v1/setup":
                return json(#"{"required":false}"#)
            case "/rest/getOpenSubsonicExtensions":
                return json("""
                {"subsonic-response":{"status":"ok","type":"hearthsound","serverVersion":"0.7.2"}}
                """)
            default:
                return json("{}", status: 404)
            }
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }

        let result = try await ServerProbe.probe(
            input: "127.0.0.1:\(server.port)",
            http: client
        )
        #expect(result.address.scheme == "http")
        #expect(result.address.port == Int(server.port))
        #expect(result.version == ServerVersion.minimum)
        #expect(!result.needsSetup)
        #expect(!result.isInsecurePublic)
        #expect(server.requests.contains { $0.path == "/rest/getOpenSubsonicExtensions" })
        #expect(server.requests.contains { $0.path == "/api/v1/setup" })
    }

    /// Checks an untrusted certificate stops the probe without trying http.
    @Test func certificateErrorDoesNotFallBack() async throws {
        let https = try #require(URL(string: "https://localhost:4443"))
        let plain = try #require(URL(string: "http://localhost:4443"))
        let attempts = Locked<[URL]>([])
        let details = CertificateDetails(
            name: "test",
            validFrom: Date(timeIntervalSince1970: 0),
            validUntil: Date(timeIntervalSince1970: 100),
            fingerprintSHA256: "aa",
            publicKeySHA256: "bb"
        )
        var caught: ServerProbeFailure?
        do {
            _ = try await ServerProbe.probe(
                candidates: [https, plain],
                identify: { url in
                    attempts.update { $0.append(url) }
                    throw HSError.untrustedCertificate(details, changed: false)
                },
                setupRequired: { _ in false }
            )
        } catch let failure as ServerProbeFailure {
            caught = failure
        }
        #expect(caught == .untrustedCertificate(address: https, details: details, changed: false))
        #expect(attempts.get() == [https])

        // A changed certificate reports changed: true.
        var changedFailure: ServerProbeFailure?
        do {
            _ = try await ServerProbe.probe(
                candidates: [https],
                identify: { _ in
                    throw HSError.untrustedCertificate(details, changed: true)
                },
                setupRequired: { _ in false }
            )
        } catch let failure as ServerProbeFailure {
            changedFailure = failure
        }
        #expect(changedFailure == .untrustedCertificate(address: https, details: details, changed: true))
    }

    /// Checks a same-host redirect to https restarts once with the upgraded address.
    @Test func redirectToHTTPSRestartsOnce() async throws {
        let http = try #require(URL(string: "http://music.example.com:8080/music"))
        let expected = try #require(URL(string: "https://music.example.com/music"))
        let calls = Locked<[URL]>([])
        let result = try await ServerProbe.probe(
            candidates: [http],
            identify: { url in
                calls.update { $0.append(url) }
                if url.scheme == "http" {
                    return IdentifyOutcome(
                        type: nil,
                        version: nil,
                        redirect: URL(string: "https://music.example.com/rest/getOpenSubsonicExtensions")
                    )
                }
                return IdentifyOutcome(type: "hearthsound", version: "0.7.2", redirect: nil)
            },
            setupRequired: { _ in false }
        )
        #expect(result.address == expected)
        #expect(calls.get() == [http, expected])
    }

    /// Checks a non-Hearthsound answer and an old server version fail clearly.
    @Test func identifyFailures() async throws {
        let address = try #require(URL(string: "https://music.example.com"))
        var notHearthsound: ServerProbeFailure?
        do {
            _ = try await ServerProbe.probe(
                candidates: [address],
                identify: { _ in IdentifyOutcome(type: "subsonic", version: "1.16.1", redirect: nil) },
                setupRequired: { _ in false }
            )
        } catch let failure as ServerProbeFailure {
            notHearthsound = failure
        }
        #expect(notHearthsound == .error(.notHearthsound))

        var tooOld: ServerProbeFailure?
        do {
            _ = try await ServerProbe.probe(
                candidates: [address],
                identify: { _ in IdentifyOutcome(type: "hearthsound", version: "0.7.1", redirect: nil) },
                setupRequired: { _ in false }
            )
        } catch let failure as ServerProbeFailure {
            tooOld = failure
        }
        #expect(tooOld == .error(.serverTooOld("0.7.1")))

        var needsSetupResult: ProbeResult?
        needsSetupResult = try await ServerProbe.probe(
            candidates: [address],
            identify: { _ in IdentifyOutcome(type: "hearthsound", version: "0.7.2", redirect: nil) },
            setupRequired: { _ in true }
        )
        #expect(needsSetupResult?.needsSetup == true)
        #expect(needsSetupResult?.isInsecurePublic == false)
    }

    /// Runs a probe and records the requests it sends.
    ///
    /// - Parameters:
    ///   - candidates: The addresses to try.
    ///   - access: What the system reports about an address.
    ///   - identify: Answers a request to an address.
    /// - Returns: The result or failure, and the addresses requests were sent to.
    private func run(
        _ candidates: [URL],
        access: @escaping @Sendable (URL) -> LocalNetworkAccess,
        identify: @escaping @Sendable (URL) throws -> IdentifyOutcome = { _ in Self.server }
    ) async throws -> (result: ProbeResult?, failure: ServerProbeFailure?, sent: [URL]) {
        let sent = Locked<[URL]>([])
        do {
            let result = try await ServerProbe.probe(
                candidates: candidates,
                localNetworkAccess: { access($0) },
                identify: { url in
                    sent.update { $0.append(url) }
                    return try identify(url)
                },
                setupRequired: { _ in false }
            )
            return (result, nil, sent.get())
        } catch let failure as ServerProbeFailure {
            return (nil, failure, sent.get())
        }
    }

    /// The answer of a supported server.
    private static let server = IdentifyOutcome(type: "hearthsound", version: "0.7.2", redirect: nil)

    /// Checks allowed access sends each request once.
    @Test func allowedAccessSendsOneRequest() async throws {
        let address = try #require(URL(string: "https://music.example.com"))
        let run = try await run([address], access: { _ in .allowed })
        #expect(run.result?.address == address)
        #expect(run.sent == [address])
    }

    /// Checks denied access ends with the local network message and sends nothing to any candidate.
    @Test func deniedAccessNamesTheLocalNetwork() async throws {
        let https = try #require(URL(string: "https://192.168.1.5:4399"))
        let plain = try #require(URL(string: "http://192.168.1.5:4399"))
        let run = try await run([https, plain], access: { _ in .denied })
        #expect(run.failure == .error(.localNetworkDenied))
        #expect(run.sent.isEmpty)
    }

    /// Checks a local server that does not answer over https is still tried over http.
    @Test func unreachableAddressTriesTheNext() async throws {
        let https = try #require(URL(string: "https://192.168.1.5"))
        let plain = try #require(URL(string: "http://192.168.1.5:4399"))
        let run = try await run([https, plain], access: { $0 == https ? .unreachable : .allowed })
        #expect(run.result?.address == plain)
        #expect(run.sent == [plain])
    }

    /// Checks a server that answers nowhere is not blamed on the local network.
    @Test func unreachableEverywhereIsUnreachable() async throws {
        let https = try #require(URL(string: "https://192.168.1.5:4399"))
        let plain = try #require(URL(string: "http://192.168.1.5:4399"))
        let run = try await run([https, plain], access: { _ in .unreachable })
        #expect(run.failure == .error(.unreachable))
    }

    /// Checks a device without a network says so after one request.
    @Test func noNetworkIsOfflineAtOnce() async throws {
        let address = try #require(URL(string: "https://music.example.com"))
        let run = try await run([address], access: { _ in .allowed }) { _ in throw HSError.offline }
        #expect(run.failure == .error(.offline))
        #expect(run.sent == [address])
    }
}

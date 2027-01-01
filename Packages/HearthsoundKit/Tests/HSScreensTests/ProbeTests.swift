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
                localNetworkAccess: { _, _ in .notBlocked },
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
                localNetworkAccess: { _, _ in .notBlocked },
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
            localNetworkAccess: { _, _ in .notBlocked },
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

    /// Checks an unreachable local candidate asks about the local network permission.
    @Test func localNetworkDeniedStopsProbe() async throws {
        let https = try #require(URL(string: "https://192.168.1.5:4399"))
        let plain = try #require(URL(string: "http://192.168.1.5:4399"))
        let calls = Locked(0)
        var caught: ServerProbeFailure?
        do {
            _ = try await ServerProbe.probe(
                candidates: [https, plain],
                localNetworkAccess: { host, port in
                    #expect(host == "192.168.1.5")
                    #expect(port == 4399)
                    return .denied
                },
                identify: { _ in
                    calls.update { $0 += 1 }
                    throw HSError.unreachable
                },
                setupRequired: { _ in false }
            )
        } catch let failure as ServerProbeFailure {
            caught = failure
        }
        #expect(caught == .error(.localNetworkDenied))
        #expect(calls.get() == 1)
    }

    /// Checks an offline local candidate asks about local network permission too.
    @Test func offlineLocalDeniedBecomesDenied() async throws {
        let https = try #require(URL(string: "https://192.168.1.5:4399"))
        var caught: ServerProbeFailure?
        do {
            _ = try await ServerProbe.probe(
                candidates: [https],
                localNetworkAccess: { host, port in
                    #expect(host == "192.168.1.5")
                    #expect(port == 4399)
                    return .denied
                },
                identify: { _ in throw HSError.offline },
                setupRequired: { _ in false }
            )
        } catch let failure as ServerProbeFailure {
            caught = failure
        }
        #expect(caught == .error(.localNetworkDenied))
    }

    /// Checks an offline public host name is checked for local network access too.
    @Test func offlinePublicHostDeniedBecomesDenied() async throws {
        let address = try #require(URL(string: "https://music.example.com"))
        var caught: ServerProbeFailure?
        do {
            _ = try await ServerProbe.probe(
                candidates: [address],
                localNetworkAccess: { host, port in
                    #expect(host == "music.example.com")
                    #expect(port == 443)
                    return .denied
                },
                identify: { _ in throw HSError.offline },
                setupRequired: { _ in false }
            )
        } catch let failure as ServerProbeFailure {
            caught = failure
        }
        #expect(caught == .error(.localNetworkDenied))
    }

    /// Checks a blocked candidate is probed again once the permission is granted.
    @Test func grantedAccessRetriesOnce() async throws {
        let address = try #require(URL(string: "https://music.example.com"))
        let calls = Locked(0)
        let result = try await ServerProbe.probe(
            candidates: [address],
            localNetworkAccess: { _, _ in .granted },
            identify: { _ in
                let attempt = calls.update { count -> Int in
                    count += 1
                    return count
                }
                if attempt == 1 { throw HSError.offline }
                return IdentifyOutcome(type: "hearthsound", version: "0.7.2", redirect: nil)
            },
            setupRequired: { _ in false }
        )
        #expect(result.address == address)
        #expect(calls.get() == 2)
    }

    /// Checks a candidate that still fails after the grant is identified only twice.
    @Test func grantedAccessRetriesAtMostOnce() async throws {
        let address = try #require(URL(string: "https://music.example.com"))
        let calls = Locked(0)
        var caught: ServerProbeFailure?
        do {
            _ = try await ServerProbe.probe(
                candidates: [address],
                localNetworkAccess: { _, _ in .granted },
                identify: { _ in
                    calls.update { $0 += 1 }
                    throw HSError.offline
                },
                setupRequired: { _ in false }
            )
        } catch let failure as ServerProbeFailure {
            caught = failure
        }
        #expect(caught == .error(.offline))
        #expect(calls.get() == 2)
    }
}

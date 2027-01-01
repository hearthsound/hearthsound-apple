// SPDX-License-Identifier: MPL-2.0
// ServerProbe: identifies a Hearthsound server from the candidates of a typed address.
import Foundation
import HSModel
import HSNativeAPI
import HSRestAPI
import HSTransport

/// What a successful probe found.
package struct ProbeResult: Sendable, Equatable {
    /// The address that answered.
    package let address: URL
    /// The server version.
    package let version: ServerVersion
    /// Whether the server still needs its first administrator.
    package let needsSetup: Bool
    /// Whether the address is plain HTTP to a non-local host.
    package let isInsecurePublic: Bool

    /// Creates a probe result.
    package init(address: URL, version: ServerVersion, needsSetup: Bool, isInsecurePublic: Bool) {
        self.address = address
        self.version = version
        self.needsSetup = needsSetup
        self.isInsecurePublic = isInsecurePublic
    }
}

/// Why a probe stopped before finding a usable server.
package enum ServerProbeFailure: Error, Sendable, Equatable {
    /// The server presented an untrusted certificate for an address.
    case untrustedCertificate(address: URL, details: CertificateDetails, changed: Bool)
    /// Another error, with the address left out.
    case error(HSError)
}

/// Probes typed addresses for a Hearthsound server.
package enum ServerProbe {
    /// Probes the candidates of a typed address.
    ///
    /// - Parameters:
    ///   - input: The text the user typed.
    ///   - http: The HTTP client to use.
    ///   - localNetworkAccess: Reports how local network privacy affected a host and port.
    /// - Returns: The first usable server.
    package static func probe(
        input: String,
        http: HTTPClient,
        localNetworkAccess: @escaping @Sendable (String, Int) async -> LocalNetworkAccess = { _, _ in .notBlocked }
    ) async throws -> ProbeResult {
        let candidates = ServerAddress.candidates(for: input)
        guard !candidates.isEmpty else {
            throw ServerProbeFailure.error(.unreachable)
        }
        return try await probe(
            candidates: candidates,
            http: http,
            localNetworkAccess: localNetworkAccess
        )
    }

    /// Probes an explicit candidate list in order.
    ///
    /// `unreachable` tries the next candidate; an untrusted certificate stops
    /// at once and never falls back to plain HTTP; a same-host redirect to
    /// `https` restarts once with the upgraded address. A server that does not
    /// identify as Hearthsound fails with `notHearthsound`; a version below
    /// 0.7.2 fails with `serverTooOld`.
    ///
    /// - Parameters:
    ///   - candidates: The base URLs to try, in order.
    ///   - http: The HTTP client to use.
    ///   - localNetworkAccess: Reports how local network privacy affected a host and port.
    /// - Returns: The first usable server.
    package static func probe(
        candidates initial: [URL],
        http: HTTPClient,
        localNetworkAccess: @escaping @Sendable (String, Int) async -> LocalNetworkAccess = { _, _ in .notBlocked }
    ) async throws -> ProbeResult {
        try await probe(
            candidates: initial,
            localNetworkAccess: localNetworkAccess,
            identify: { url in
                try await RestClient.identifyDetailed(address: url, http: http)
            },
            setupRequired: { url in
                let connection = ServerConnection(
                    address: url,
                    apiKey: nil,
                    clientName: "hearthsound-ios"
                )
                return try await NativeAPI(connection: connection, http: http).setupRequired()
            }
        )
    }

    /// Probes candidate URLs with injected identify and setup operations.
    ///
    /// - Parameters:
    ///   - initial: The base URLs to try, in order.
    ///   - localNetworkAccess: Reports how local network privacy affected a host and port.
    ///   - identify: Identifies one candidate.
    ///   - setupRequired: Reads whether a candidate needs setup.
    /// - Returns: The first usable server.
    package static func probe(
        candidates initial: [URL],
        localNetworkAccess: @escaping @Sendable (String, Int) async -> LocalNetworkAccess = { _, _ in .notBlocked },
        identify: @escaping @Sendable (URL) async throws -> IdentifyOutcome,
        setupRequired: @escaping @Sendable (URL) async throws -> Bool
    ) async throws -> ProbeResult {
        var candidates = initial
        var index = 0
        var restarted: Set<URL> = []
        var retriedAfterGrant: Set<URL> = []
        var lastError: HSError = .unreachable

        while index < candidates.count {
            let candidate = candidates[index]
            index += 1
            do {
                let outcome = try await identify(candidate)
                if let redirect = outcome.redirect {
                    if let upgraded = upgradedHTTPS(candidate: candidate, redirect: redirect),
                       !restarted.contains(candidate) {
                        restarted.insert(candidate)
                        candidates.insert(upgraded, at: index)
                        continue
                    }
                    throw ServerProbeFailure.error(.notHearthsound)
                }
                guard outcome.type?.lowercased() == "hearthsound" else {
                    throw ServerProbeFailure.error(.notHearthsound)
                }
                guard let versionText = outcome.version,
                      let version = ServerVersion(versionText) else {
                    throw ServerProbeFailure.error(.notHearthsound)
                }
                guard version >= ServerVersion.minimum else {
                    throw ServerProbeFailure.error(.serverTooOld(version.description))
                }
                let needsSetup: Bool
                do {
                    needsSetup = try await setupRequired(candidate)
                } catch let error as HSError {
                    throw ServerProbeFailure.error(error)
                } catch {
                    throw ServerProbeFailure.error(.decoding)
                }
                let host = candidate.host ?? ""
                let insecure = candidate.scheme?.lowercased() == "http"
                    && !ServerAddress.isLocal(host: host)
                return ProbeResult(
                    address: candidate,
                    version: version,
                    needsSetup: needsSetup,
                    isInsecurePublic: insecure
                )
            } catch let failure as ServerProbeFailure {
                throw failure
            } catch let error as HSError {
                switch error {
                case .untrustedCertificate(let details, let changed):
                    throw ServerProbeFailure.untrustedCertificate(
                        address: candidate,
                        details: details,
                        changed: changed
                    )
                case .unreachable, .offline:
                    let host = candidate.host ?? ""
                    let port = candidate.port
                        ?? (candidate.scheme?.lowercased() == "https" ? 443 : 80)
                    switch await localNetworkAccess(host, port) {
                    case .denied:
                        throw ServerProbeFailure.error(.localNetworkDenied)
                    case .granted:
                        if !retriedAfterGrant.contains(candidate) {
                            retriedAfterGrant.insert(candidate)
                            candidates.insert(candidate, at: index)
                            continue
                        }
                    case .notBlocked:
                        break
                    }
                    if error == .offline {
                        throw ServerProbeFailure.error(.offline)
                    }
                    lastError = error
                    continue
                case .notFound, .decoding:
                    throw ServerProbeFailure.error(.notHearthsound)
                default:
                    throw ServerProbeFailure.error(error)
                }
            } catch {
                throw ServerProbeFailure.error(.unreachable)
            }
        }
        throw ServerProbeFailure.error(lastError)
    }

    /// Builds the https upgrade of a candidate from a redirect on the same host.
    private static func upgradedHTTPS(candidate: URL, redirect: URL) -> URL? {
        guard redirect.scheme?.lowercased() == "https",
              redirect.host?.lowercased() == candidate.host?.lowercased()
        else { return nil }
        guard var components = URLComponents(url: candidate, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.scheme = "https"
        components.port = redirect.port
        return components.url
    }
}

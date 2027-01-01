// SPDX-License-Identifier: MPL-2.0
// TrustEvaluation: evaluates server trust against pins.
import CryptoKit
import Foundation
import HSModel
import Security

extension TrustPolicy {
    /// Evaluates a server trust challenge against the pins and the system trust store.
    ///
    /// A pinned host is accepted when the SHA-256 of the leaf certificate's
    /// external public key representation equals the pin, and cancelled with
    /// `changed: true` otherwise. An unpinned host defers to the system trust
    /// evaluation; a failure is recorded with `changed: false` and the
    /// challenge is cancelled.
    ///
    /// - Parameters:
    ///   - trust: The server trust from the challenge.
    ///   - host: The protection space host.
    ///   - port: The protection space port.
    ///   - taskIdentifier: The URL session task the record belongs to; nil does not record it.
    /// - Returns: The challenge disposition, the credential to use, if any, and the trust failure when there was one.
    func evaluate(
        trust: SecTrust,
        host: String,
        port: Int,
        taskIdentifier: Int?
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?, RecordedTrust?) {
        if let pin = pin(host: host, port: port) {
            guard let keyData = Self.publicKeyData(from: trust) else {
                return (.cancelAuthenticationChallenge, nil, nil)
            }
            if Self.sha256Hex(keyData) == pin {
                return (.useCredential, URLCredential(trust: trust), nil)
            }
            let recorded = Self.certificateDetails(from: trust, host: host).map {
                RecordedTrust(details: $0, changed: true)
            }
            if let recorded, let taskIdentifier {
                record(recorded.details, changed: true, forTask: taskIdentifier)
            }
            return (.cancelAuthenticationChallenge, nil, recorded)
        }
        if SecTrustEvaluateWithError(trust, nil) {
            return (.performDefaultHandling, nil, nil)
        }
        let recorded = Self.certificateDetails(from: trust, host: host).map {
            RecordedTrust(details: $0, changed: false)
        }
        if let recorded, let taskIdentifier {
            record(recorded.details, changed: false, forTask: taskIdentifier)
        }
        return (.cancelAuthenticationChallenge, nil, recorded)
    }

    /// Returns the leaf certificate of a trust, when there is one.
    private static func leafCertificate(from trust: SecTrust) -> SecCertificate? {
        if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] {
            return chain.first
        }
        return nil
    }

    /// Returns the external representation of the leaf certificate's public key.
    private static func publicKeyData(from trust: SecTrust) -> Data? {
        guard let certificate = leafCertificate(from: trust),
              let key = SecCertificateCopyKey(certificate),
              let data = SecKeyCopyExternalRepresentation(key, nil) as Data?
        else { return nil }
        return data
    }

    /// Builds the certificate details the trust sheet shows.
    ///
    /// The name is the certificate subject summary, or the connected host
    /// when the certificate has an empty subject, as local proxies such as
    /// Caddy issue.
    private static func certificateDetails(from trust: SecTrust, host: String) -> CertificateDetails? {
        guard let certificate = leafCertificate(from: trust) else { return nil }
        let summary = (SecCertificateCopySubjectSummary(certificate) as String?) ?? ""
        let name = summary.isEmpty ? host : summary
        let validFrom = (SecCertificateCopyNotValidBeforeDate(certificate) as Date?) ?? Date()
        let validUntil = (SecCertificateCopyNotValidAfterDate(certificate) as Date?) ?? Date()
        let der = SecCertificateCopyData(certificate) as Data
        let keyData = publicKeyData(from: trust) ?? Data()
        return CertificateDetails(
            name: name,
            validFrom: validFrom,
            validUntil: validUntil,
            fingerprintSHA256: sha256Hex(der),
            publicKeySHA256: sha256Hex(keyData)
        )
    }

    /// Returns the lowercase hex SHA-256 of some bytes.
    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", Int($0)) }.joined()
    }
}

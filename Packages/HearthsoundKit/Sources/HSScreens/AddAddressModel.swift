// SPDX-License-Identifier: MPL-2.0
// AddAddressModel: probes a typed address and adds it to the account when the same user answers there.
import Foundation
import HSModel
import HSNativeAPI
import HSRestAPI
import HSTransport
import Observation

/// Why an address could not be added, for the add-address sheet to show.
package enum AddAddressFailure: Equatable, Sendable {
    /// The address is already in the list.
    case duplicate
    /// Another server, or another user, answers at the address.
    case differentServer
    /// Another failure, such as no answer.
    case message(StatusMessage)
}

/// The add-address sheet's flow: probe the typed address, trust its certificate, confirm plain
/// HTTP and check that the same user answers there.
@MainActor
@Observable
package final class AddAddressModel {
    /// What the sheet is doing.
    package enum Phase: Sendable, Equatable {
        /// Waiting for input.
        case idle
        /// Probing the typed address.
        case probing
        /// Showing the certificate of a server that is not trusted yet.
        case certificate
        /// Asking to confirm plain HTTP to a public address.
        case plainHTTPWarning
    }

    /// The address text the user typed.
    package var address = "" {
        didSet {
            guard address != oldValue, phase == .probing else { return }
            probeTask?.cancel()
            phase = .idle
        }
    }
    /// The current phase.
    package private(set) var phase: Phase = .idle
    /// The certificate waiting for trust.
    package private(set) var certificate: CertificateDetails?
    /// Whether the certificate's public key changed from the saved pin.
    package private(set) var certificateChanged = false
    /// Why the last try failed, when it did.
    package private(set) var failure: AddAddressFailure?
    /// Called after the address was added.
    package var onAdded: (() -> Void)?

    private weak var session: SessionModel?
    private var pendingTrustAddress: URL?
    private var pendingPlainResult: ProbeResult?
    private var lastProbeText = ""
    private var probeTask: Task<Void, Never>?

    /// Creates the model over a session.
    ///
    /// - Parameter session: The signed-in session the address is added to.
    package init(session: SessionModel) {
        self.session = session
    }

    /// Probes the typed address.
    package func probe() {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        failure = nil
        lastProbeText = text
        certificate = nil
        certificateChanged = false
        pendingTrustAddress = nil
        pendingPlainResult = nil
        startProbe(text: text)
    }

    /// Trusts the shown certificate's public key and probes again.
    package func trustCertificate() {
        guard let address = pendingTrustAddress, let details = certificate, let session else { return }
        session.certificateTrust.setPin(details.publicKeySHA256, for: address)
        certificate = nil
        pendingTrustAddress = nil
        startProbe(text: lastProbeText)
    }

    /// Dismisses the certificate without trusting it.
    package func cancelCertificate() {
        certificate = nil
        certificateChanged = false
        pendingTrustAddress = nil
        phase = .idle
    }

    /// Continues past the plain HTTP warning.
    package func confirmPlainHTTP() {
        guard let result = pendingPlainResult else { return }
        pendingPlainResult = nil
        finishProbe(result)
    }

    /// Cancels the plain HTTP warning.
    package func cancelPlainHTTP() {
        pendingPlainResult = nil
        phase = .idle
    }

    /// Starts a probe task for an address text.
    private func startProbe(text: String) {
        guard let session else { return }
        probeTask?.cancel()
        failure = nil
        phase = .probing
        let http = session.httpClient
        let localNetworkAccess = session.localNetworkAccess
        probeTask = Task { [weak self] in
            do {
                let result = try await ServerProbe.probe(
                    input: text,
                    http: http,
                    localNetworkAccess: localNetworkAccess
                )
                guard !Task.isCancelled, let self else { return }
                self.handleProbe(result)
            } catch let failure as ServerProbeFailure {
                guard !Task.isCancelled, let self else { return }
                self.handleProbeFailure(failure)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.failure = .message(.server)
                self.phase = .idle
            }
        }
    }

    /// Handles a successful probe, warning first about plain HTTP to a public host.
    private func handleProbe(_ result: ProbeResult) {
        if result.isInsecurePublic {
            pendingPlainResult = result
            phase = .plainHTTPWarning
        } else {
            finishProbe(result)
        }
    }

    /// Handles a failed probe.
    private func handleProbeFailure(_ failure: ServerProbeFailure) {
        switch failure {
        case .untrustedCertificate(let address, let details, let changed):
            certificate = details
            certificateChanged = changed
            pendingTrustAddress = address
            phase = .certificate
        case .error(let error):
            self.failure = .message(StatusMessage(error: error))
            phase = .idle
        }
    }

    /// Checks the user id at the probed address and adds it to the account.
    private func finishProbe(_ result: ProbeResult) {
        guard let session else { return }
        phase = .idle
        Task { [weak self] in
            guard let self, let session = self.session else { return }
            let host = result.address.host ?? ""
            let pin = session.certificateTrust.pin(host: host, port: TrustPolicy.port(of: result.address))
            if let error = await session.addAddress(result.address, pinnedKey: pin) {
                switch error {
                case .duplicate:
                    self.failure = .duplicate
                case .differentServer:
                    self.failure = .differentServer
                }
                return
            }
            _ = session
            self.failure = nil
            self.onAdded?()
        }
    }

    /// Stops the probe task when the sheet closes.
    package func stop() {
        probeTask?.cancel()
        probeTask = nil
    }
}

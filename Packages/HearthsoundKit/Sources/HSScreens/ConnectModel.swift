// SPDX-License-Identifier: MPL-2.0
// ConnectModel: probes a typed address and drives attest, setup, sign-in and certificates.
import Foundation
import HSModel
import HSNativeAPI
import HSStore
import HSTransport
import Observation

/// The onboarding flow from a typed address to a signed-in account.
@MainActor
@Observable
package final class ConnectModel {
    /// What the connect screen is doing.
    package enum Phase: Sendable, Equatable {
        /// Waiting for input.
        case idle
        /// Probing the candidate addresses.
        case probing
        /// Showing the certificate of a server that is not trusted yet.
        case certificate
        /// Asking to confirm plain HTTP to a public address.
        case plainHTTPWarning
        /// The server needs its first administrator.
        case needsSetup
        /// Showing the sign-in form.
        case signingIn
        /// The connect attempt failed with a message.
        case failed(StatusMessage)
    }

    /// The address text the user typed.
    package var address: String {
        didSet {
            guard address != oldValue, phase == .probing else { return }
            probeTask?.cancel()
            phase = .idle
        }
    }
    /// The current phase.
    package private(set) var phase: Phase = .idle
    /// The certificate of the server waiting for trust.
    package private(set) var certificate: CertificateDetails?
    /// Whether the certificate's public key changed from the saved pin.
    package private(set) var certificateChanged = false
    /// The server address shown by the needs-setup state.
    package private(set) var needsSetupAddress: URL?
    /// The sign-in form, when the phase is `signingIn`.
    package private(set) var signIn: SignInModel?
    /// A notice shown above the address field, such as a key that still needs removal.
    package var notice: StatusMessage?
    /// The saved accounts the screen lists under the address field; empty in the Add Account sheet.
    package let savedAccounts: [Account]
    /// Called when an account is signed in and stored, with its key.
    package var onSignedIn: ((Account, String) -> Void)?
    /// Called when a saved account is picked, with its id; true when the switch started.
    package var onSelectAccount: ((String) async -> Bool)?

    private let dependencies: AppDependencies
    private let http: HTTPClient
    private let trustPolicy: TrustPolicy
    private let accountStore: AccountStore
    private let clientName: String
    private var pendingTrustAddress: URL?
    private var pendingPlainResult: ProbeResult?
    private var lastProbeText = ""
    private var probeTask: Task<Void, Never>?

    /// Creates a connect model.
    ///
    /// - Parameters:
    ///   - dependencies: The app's dependencies.
    ///   - http: The HTTP client, sharing the trust policy.
    ///   - trustPolicy: The certificate pin and trust result policy.
    ///   - accountStore: The account store receiving the new account.
    ///   - clientName: The Subsonic client name for this install.
    ///   - initialAddress: An address to prefill.
    ///   - notice: A notice shown above the address field.
    ///   - savedAccounts: The saved accounts shown under the address field.
    package init(
        dependencies: AppDependencies,
        http: HTTPClient,
        trustPolicy: TrustPolicy,
        accountStore: AccountStore,
        clientName: String,
        initialAddress: String? = nil,
        notice: StatusMessage? = nil,
        savedAccounts: [Account] = []
    ) {
        self.dependencies = dependencies
        self.http = http
        self.trustPolicy = trustPolicy
        self.accountStore = accountStore
        self.clientName = clientName
        self.address = initialAddress ?? ""
        self.notice = notice
        self.savedAccounts = savedAccounts
    }

    /// Stops the connect model when its sheet closed: cancels the probe and any sign-in, which discards a key already made.
    package func stop() {
        probeTask?.cancel()
        probeTask = nil
        cancelSignIn()
    }

    /// Picks a saved account from the list, showing that it could not be read when the switch does not start.
    ///
    /// - Parameter id: The saved account's id.
    package func selectAccount(_ id: String) {
        Task { [weak self] in
            guard let self else { return }
            let started = await self.onSelectAccount?(id) ?? false
            guard !started else { return }
            self.phase = .failed(.accountNotReadable)
        }
    }

    /// Probes the typed address.
    package func connect() {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        notice = nil
        lastProbeText = text
        certificate = nil
        certificateChanged = false
        pendingTrustAddress = nil
        pendingPlainResult = nil
        needsSetupAddress = nil
        startProbe(text: text)
    }

    /// Trusts the shown certificate's public key and probes again.
    package func trustCertificate() {
        guard let address = pendingTrustAddress, let details = certificate else { return }
        trustPolicy.setPin(details.publicKeySHA256, for: address)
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

    /// Cancels the sign-in form and returns to the address form.
    package func cancelSignIn() {
        signIn?.cancel()
        signIn = nil
        phase = .idle
    }

    /// Continues past the plain HTTP warning.
    package func confirmPlainHTTP() {
        guard let result = pendingPlainResult else { return }
        finishProbe(result)
    }

    /// Cancels the plain HTTP warning.
    package func cancelPlainHTTP() {
        pendingPlainResult = nil
        phase = .idle
    }

    /// Starts a probe task for an address text.
    private func startProbe(text: String) {
        probeTask?.cancel()
        phase = .probing
        let http = self.http
        let localNetworkAccess = dependencies.localNetworkAccess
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
                self.phase = .failed(.server)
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
            phase = .failed(StatusMessage(error: error))
        }
    }

    /// Moves to setup or sign-in after a probe.
    private func finishProbe(_ result: ProbeResult) {
        pendingPlainResult = nil
        if result.needsSetup {
            needsSetupAddress = result.address
            phase = .needsSetup
            return
        }
        let model = SignInModel(
            address: result.address,
            serverVersion: result.version,
            clientName: clientName,
            http: http,
            keyName: dependencies.keyName
        )
        model.onSuccess = { [weak self] user, key, keyID in
            self?.completeSignIn(result: result, user: user, key: key, keyID: keyID)
        }
        signIn = model
        phase = .signingIn
    }

    /// Stores the new account and key and reports the sign-in.
    private func completeSignIn(
        result: ProbeResult,
        user: SignedInUser,
        key: String,
        keyID: String?
    ) {
        let host = result.address.host ?? ""
        let pin = trustPolicy.pin(host: host, port: TrustPolicy.port(of: result.address))
        let account = Account(
            id: UUID().uuidString.lowercased(),
            address: result.address,
            userID: user.id,
            username: user.username,
            displayName: user.displayName,
            keyID: keyID,
            isAdmin: user.isAdmin,
            canAcquire: user.canAcquire,
            canDownload: user.canDownload,
            pinnedKeySHA256: pin,
            serverVersion: result.version
        )
        Task { [weak self] in
            guard let self else { return }
            do {
                let saved = try await self.store(account, key: key)
                self.onSignedIn?(saved, key)
            } catch {
                self.signIn?.discard(key: key, keyID: keyID)
                self.phase = .signingIn
                self.signIn?.fail(.keyNotSaved)
            }
        }
    }

    /// Stores the key first and then the account, in one write, as the active one.
    ///
    /// Saving can replace an older account, whose files are then deleted. With the key stored first,
    /// a sign-in that stops halfway leaves the saved accounts as they were.
    ///
    /// - Parameters:
    ///   - account: The account that signed in.
    ///   - key: Its API key.
    /// - Returns: The saved account.
    /// - Throws: When the key or the account cannot be stored; the key from before is then put back.
    private func store(_ account: Account, key: String) async throws -> Account {
        let secrets = dependencies.secrets
        let id = await accountStore.savedID(for: account)
        let previousKey = try? secrets.secret(for: id)
        try secrets.setSecret(key, for: id)
        do {
            return try await accountStore.save(account)
        } catch {
            if let previousKey {
                try? secrets.setSecret(previousKey, for: id)
            } else {
                try? secrets.removeSecret(for: id)
            }
            throw error
        }
    }
}

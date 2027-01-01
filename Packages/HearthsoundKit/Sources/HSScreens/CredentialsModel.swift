// SPDX-License-Identifier: MPL-2.0
// CredentialsModel: the API keys and app passwords list and the form that creates one.
import Foundation
import HSModel
import Observation

/// The list of API keys or app passwords of one kind: loading, revoking and creating.
///
/// Nothing is stored on the phone: the list and the new secret live in memory until the page goes away.
@MainActor
@Observable
package final class CredentialsModel {
    /// What the list is doing.
    package enum Phase: Equatable, Sendable {
        /// Reading the list for the first time.
        case loading
        /// The list was read; it may be empty.
        case loaded
        /// Reading the list failed and nothing is shown yet.
        case failed(HSError)
    }

    /// Why revoking one credential failed.
    package struct RevokeFailure: Equatable, Sendable {
        /// The id of the credential that stayed in the list.
        package let id: String
        /// Why revoking it failed.
        package let error: HSError

        /// Creates a revoke failure.
        ///
        /// - Parameters:
        ///   - id: The id of the credential that stayed in the list.
        ///   - error: Why revoking it failed.
        package init(id: String, error: HSError) {
            self.id = id
            self.error = error
        }
    }

    /// Which kind of credential the list shows.
    package let kind: CredentialKind
    /// The list's phase.
    package private(set) var phase: Phase = .loading
    /// The credentials, newest first as the server sends them.
    package private(set) var credentials: [Credential] = []
    /// Why the last reload failed.
    package private(set) var loadFailure: HSError?
    /// The credential whose revoke failed, kept until it is revoked or gone from the list.
    package private(set) var revokeFailure: RevokeFailure?

    /// Why the last reload or revoke failed, shown below the list.
    package var failure: HSError? {
        revokeFailure?.error ?? loadFailure
    }

    private let listRequest: @MainActor () async throws -> [Credential]
    private let createRequest: @MainActor (String) async throws -> CreatedCredential
    private let revokeRequest: @MainActor (String) async throws -> Void
    private let onUnauthorized: @MainActor () -> Void
    /// Ids revoked while the page was open, so a list answer that arrives late does not bring them back.
    private var revokedIDs: Set<String> = []
    /// Counts the loads started, so a late answer of an older load changes nothing.
    private var loadCount = 0

    /// Creates the list model.
    ///
    /// - Parameters:
    ///   - kind: Which kind of credential the list shows.
    ///   - list: Reads the account's credentials of that kind.
    ///   - create: Creates one credential with the name given.
    ///   - revoke: Revokes one credential by its id.
    ///   - onUnauthorized: Called when the server refuses the key.
    package init(
        kind: CredentialKind,
        list: @escaping @MainActor () async throws -> [Credential],
        create: @escaping @MainActor (String) async throws -> CreatedCredential,
        revoke: @escaping @MainActor (String) async throws -> Void,
        onUnauthorized: @escaping @MainActor () -> Void = {}
    ) {
        self.kind = kind
        self.listRequest = list
        self.createRequest = create
        self.revokeRequest = revoke
        self.onUnauthorized = onUnauthorized
    }

    /// Reads the list from the server.
    ///
    /// A failed reload keeps the list that is shown; the error goes to `loadFailure`. When several
    /// loads overlap, the answer of the newest one wins and the others change nothing.
    package func load() async {
        loadCount += 1
        let sequence = loadCount
        do {
            let loaded = try await listRequest()
            guard sequence == loadCount else { return }
            credentials = loaded.filter { !revokedIDs.contains($0.id) }
            phase = .loaded
            loadFailure = nil
            if let revokeFailure, !credentials.contains(where: { $0.id == revokeFailure.id }) {
                self.revokeFailure = nil
            }
        } catch let error as HSError {
            guard sequence == loadCount, error != .cancelled else { return }
            fail(error)
        } catch {
            guard sequence == loadCount else { return }
            fail(.unreachable)
        }
    }

    /// Creates one credential under the name the form checked.
    ///
    /// - Parameter name: The name the listener typed.
    /// - Returns: The new credential with its secret, or why creating failed.
    package func create(name: String) async -> Result<CreatedCredential, HSError> {
        do {
            return .success(try await createRequest(name))
        } catch let error as HSError {
            if error == .unauthorized {
                onUnauthorized()
            }
            return .failure(error)
        } catch {
            return .failure(.unreachable)
        }
    }

    /// Revokes one credential. One the server no longer has counts as revoked.
    ///
    /// A failed revoke keeps the row and puts the error in `revokeFailure`, which stays until that
    /// credential is gone, so a reload that succeeds does not hide it.
    ///
    /// - Parameter credential: The credential to revoke.
    /// - Returns: Why revoking failed, or nil when the credential is gone.
    package func revoke(_ credential: Credential) async -> HSError? {
        revokeFailure = nil
        do {
            try await revokeRequest(credential.id)
        } catch let error as HSError {
            guard error == .notFound else {
                if error == .unauthorized {
                    onUnauthorized()
                }
                revokeFailure = RevokeFailure(id: credential.id, error: error)
                return error
            }
        } catch {
            revokeFailure = RevokeFailure(id: credential.id, error: .unreachable)
            return .unreachable
        }
        revokedIDs.insert(credential.id)
        credentials.removeAll { $0.id == credential.id }
        return nil
    }

    /// Applies a failed load: Sign In opens on a refused key, and the list stays when it was shown.
    ///
    /// - Parameter error: Why the request failed.
    private func fail(_ error: HSError) {
        if error == .unauthorized {
            onUnauthorized()
        }
        loadFailure = error
        phase = credentials.isEmpty ? .failed(error) : .loaded
    }
}

/// The form that creates one credential: the name, its check and the phases until the secret is shown.
@MainActor
@Observable
package final class CredentialFormModel {
    /// What the form is doing.
    package enum Phase: Equatable, Sendable {
        /// Waiting for a name.
        case naming
        /// Creating the credential.
        case creating
        /// The credential exists; its secret is shown once.
        case created(CreatedCredential)
        /// Creating failed; the name stays.
        case failed(HSError)
    }

    /// What is wrong with the name typed.
    package enum NameProblem: Equatable, Sendable {
        /// No name was typed.
        case empty
        /// The name is longer than the server accepts.
        case tooLong
    }

    /// The longest name the server accepts, in Unicode scalars.
    package static let maximumNameLength = 64

    /// The name typed for the new credential.
    package var name = ""
    /// What is wrong with the name, once Create was tapped.
    package private(set) var nameProblem: NameProblem?
    /// The form's phase.
    package private(set) var phase: Phase = .naming

    private let create: @MainActor (String) async -> Result<CreatedCredential, HSError>

    /// Creates the form over the action that creates the credential.
    ///
    /// - Parameter create: Creates the credential with the name given.
    package init(create: @escaping @MainActor (String) async -> Result<CreatedCredential, HSError>) {
        self.create = create
    }

    /// Whether the Create button may be tapped: not while creating and not after the secret is shown.
    package var canCreate: Bool {
        switch phase {
        case .naming, .failed:
            return true
        case .creating, .created:
            return false
        }
    }

    /// Whether the secret is shown, which keeps the sheet from closing by a swipe.
    package var isCreated: Bool {
        if case .created = phase {
            return true
        }
        return false
    }

    /// Checks the name against the server's rule, then creates the credential.
    ///
    /// The name is trimmed as the server trims it, and counted in Unicode scalars as the server counts
    /// it. An empty name and one over 64 scalars are refused before anything is sent.
    package func submit() {
        guard canCreate else { return }
        nameProblem = nil
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            nameProblem = .empty
            return
        }
        guard trimmed.unicodeScalars.count <= Self.maximumNameLength else {
            nameProblem = .tooLong
            return
        }
        phase = .creating
        Task { [weak self] in
            guard let self else { return }
            let result = await self.create(trimmed)
            switch result {
            case .success(let created):
                self.phase = .created(created)
            case .failure(let error):
                self.phase = .failed(error)
            }
        }
    }
}

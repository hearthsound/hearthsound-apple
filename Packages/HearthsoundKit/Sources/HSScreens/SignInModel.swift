// SPDX-License-Identifier: MPL-2.0
// SignInModel: password or API key sign-in to one server.
import Foundation
import HSModel
import HSNativeAPI
import HSTransport
import Observation

/// Signs in to a server with a username and password, or with an API key.
@MainActor
@Observable
package final class SignInModel {
    /// The server base address.
    package let address: URL
    /// The server version, shown with the server name.
    package let serverVersion: ServerVersion
    /// The username, filled in for a re-authentication.
    package var username: String
    /// The password; never stored beyond the form.
    package var password: String = ""
    /// The pasted API key.
    package var apiKey: String = ""
    /// Whether the form asks for an API key instead of a password.
    package var isUsingAPIKey = false
    /// Whether a request is in flight.
    package private(set) var isSubmitting = false
    /// The last error, when a request failed.
    package private(set) var error: StatusMessage?
    /// Called when sign-in succeeds with the user, the key and the key id when known.
    package var onSuccess: ((SignedInUser, String, String?) -> Void)?

    private let clientName: String
    private let keyName: String
    private let http: HTTPClient
    private var requestTask: Task<Void, Never>?

    /// Creates a sign-in model.
    ///
    /// - Parameters:
    ///   - address: The server base address.
    ///   - serverVersion: The server version.
    ///   - clientName: The Subsonic client name for API key validation.
    ///   - http: The HTTP client.
    ///   - keyName: The name given to a created API key.
    ///   - initialUsername: The username to fill in, for a re-authentication.
    package init(
        address: URL,
        serverVersion: ServerVersion,
        clientName: String,
        http: HTTPClient,
        keyName: String,
        initialUsername: String = ""
    ) {
        self.address = address
        self.serverVersion = serverVersion
        self.username = initialUsername
        self.clientName = clientName
        self.http = http
        self.keyName = keyName
    }

    /// Whether the form has enough input to submit.
    package var canSubmit: Bool {
        if isSubmitting { return false }
        if isUsingAPIKey {
            return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
    }

    /// Switches between the password and API key forms.
    ///
    /// - Parameter useAPIKey: Whether to show the API key field.
    package func useAPIKey(_ useAPIKey: Bool) {
        isUsingAPIKey = useAPIKey
        error = nil
    }

    /// Cancels an in-flight sign-in request.
    package func cancel() {
        requestTask?.cancel()
        requestTask = nil
        isSubmitting = false
    }

    /// Shows a failure message and clears the submitting state.
    ///
    /// - Parameter message: The message shown on the form.
    package func fail(_ message: StatusMessage) {
        error = message
        isSubmitting = false
    }

    /// Revokes a newly created key that will not be kept.
    ///
    /// - Parameters:
    ///   - key: The new key's secret.
    ///   - keyID: The new key's id, when the server reported one.
    package func discard(key: String, keyID: String?) {
        guard let keyID, !keyID.isEmpty else { return }
        let connection = ServerConnection(address: address, apiKey: key, clientName: clientName)
        let api = NativeAPI(connection: connection, http: http)
        Task {
            try? await api.revokeCredential(.apiKey, id: keyID)
        }
    }

    /// Signs in with the username and password, creating a device API key.
    package func signIn() {
        guard !isSubmitting else { return }
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty else { return }
        isSubmitting = true
        error = nil
        let password = self.password
        requestTask = Task { [self] in
            do {
                let result = try await SignInService(http: http).signIn(
                    address: address,
                    username: name,
                    password: password,
                    keyName: keyName
                )
                if Task.isCancelled {
                    discard(key: result.key, keyID: result.keyID)
                    return
                }
                isSubmitting = false
                self.password = ""
                onSuccess?(result.0, result.key, result.keyID)
            } catch let error as HSError {
                guard !Task.isCancelled else { return }
                fail(StatusMessage(error: error))
            } catch {
                guard !Task.isCancelled else { return }
                fail(.server)
            }
        }
    }

    /// Validates the pasted API key and signs in with it.
    package func signInWithAPIKey() {
        guard !isSubmitting else { return }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        isSubmitting = true
        error = nil
        let connection = ServerConnection(address: address, apiKey: key, clientName: clientName)
        let api = NativeAPI(connection: connection, http: http)
        requestTask = Task { [self] in
            do {
                let user = try await api.session()
                guard !Task.isCancelled else { return }
                isSubmitting = false
                onSuccess?(user, key, nil)
            } catch let error as HSError {
                guard !Task.isCancelled else { return }
                if error == .unauthorized {
                    fail(.apiKeyRejected)
                } else {
                    fail(StatusMessage(error: error))
                }
            } catch {
                guard !Task.isCancelled else { return }
                fail(.server)
            }
        }
    }
}

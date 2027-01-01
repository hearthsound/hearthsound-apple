// SPDX-License-Identifier: MPL-2.0
// Credentials: API keys and app passwords that other programs sign in with.
import Foundation

/// Which kind of credential another program uses to sign in.
package enum CredentialKind: Hashable, Sendable {
    /// An API key, for a program that sends it as a bearer token or as `apiKey`.
    case apiKey
    /// An app password, for a music app that signs in with a username and password.
    case appPassword
}

/// One API key or app password of the account, as the list shows it, without its secret.
package struct Credential: Hashable, Sendable, Identifiable {
    /// The credential's client id: `ak_...` for an API key, `ap_...` for an app password.
    package let id: String
    /// What the credential is for.
    package let name: String
    /// An API key's leading characters, `hs_` and eight more; nil for an app password.
    package let prefix: String?
    /// When the credential was created.
    package let createdAt: Date
    /// When it last signed a request in, or nil when it never has.
    package let lastUsedAt: Date?

    /// Creates a credential.
    ///
    /// - Parameters:
    ///   - id: The credential's client id.
    ///   - name: What the credential is for.
    ///   - prefix: The API key's leading characters, or nil for an app password.
    ///   - createdAt: When the credential was created.
    ///   - lastUsedAt: When it last signed a request in, or nil.
    package init(
        id: String,
        name: String,
        prefix: String? = nil,
        createdAt: Date,
        lastUsedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.prefix = prefix
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
    }
}

/// A credential the server just created, with the secret it shows only once.
package struct CreatedCredential: Hashable, Sendable {
    /// The credential as the list shows it.
    package let credential: Credential
    /// The secret to enter in the other program.
    package let secret: String

    /// Creates a created credential.
    ///
    /// - Parameters:
    ///   - credential: The credential as the list shows it.
    ///   - secret: The secret, shown only in this answer.
    package init(credential: Credential, secret: String) {
        self.credential = credential
        self.secret = secret
    }
}

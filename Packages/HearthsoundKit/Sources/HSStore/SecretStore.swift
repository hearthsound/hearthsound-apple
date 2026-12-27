// SPDX-License-Identifier: MPL-2.0
// SecretStore: the storage interface for per-account API keys.
import Foundation

/// The storage of API keys, keyed by account id.
///
/// Keys are never written into the account file; a Keychain-backed store or an
/// in-memory store provides them.
public protocol SecretStore: Sendable {
    /// Returns the key stored for an account.
    ///
    /// - Parameter accountID: The account's id.
    /// - Returns: The key, or nil when none is stored.
    /// - Throws: When the underlying store cannot be read.
    func secret(for accountID: String) throws -> String?

    /// Stores a key for an account.
    ///
    /// - Parameters:
    ///   - secret: The API key.
    ///   - accountID: The account's id.
    /// - Throws: When the underlying store cannot be written.
    func setSecret(_ secret: String, for accountID: String) throws

    /// Removes the key stored for an account.
    ///
    /// - Parameter accountID: The account's id.
    /// - Throws: When the underlying store cannot be updated.
    func removeSecret(for accountID: String) throws
}

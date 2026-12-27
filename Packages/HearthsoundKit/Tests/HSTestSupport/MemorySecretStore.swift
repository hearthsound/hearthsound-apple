// SPDX-License-Identifier: MPL-2.0
// MemorySecretStore: an in-memory SecretStore for tests.
import Foundation
import HSStore

/// An in-memory `SecretStore` for tests.
public final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String] = [:]

    /// Creates an empty store.
    public init() {}

    /// Returns the key stored for an account.
    public func secret(for accountID: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return secrets[accountID]
    }

    /// Stores a key for an account.
    public func setSecret(_ secret: String, for accountID: String) throws {
        lock.lock()
        secrets[accountID] = secret
        lock.unlock()
    }

    /// Removes the key stored for an account.
    public func removeSecret(for accountID: String) throws {
        lock.lock()
        secrets.removeValue(forKey: accountID)
        lock.unlock()
    }
}

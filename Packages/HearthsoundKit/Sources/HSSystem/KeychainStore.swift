// SPDX-License-Identifier: MPL-2.0
// KeychainStore: stores per-account API keys in the system keychain.
import Foundation
import HSModel
import HSStore
import Security

/// A `SecretStore` backed by generic password items in the system keychain.
///
/// Items use the service `app.hearthsound.Hearthsound.key`, the account id as
/// the keychain account, and the `AfterFirstUnlockThisDeviceOnly` accessibility
/// class so keys never leave the device and are available after first unlock.
public struct KeychainStore: SecretStore {
    /// The keychain service shared by every stored key.
    private static let service = "app.hearthsound.Hearthsound.key"

    /// Creates a store for the app's keychain service.
    public init() {}

    /// Returns the key stored for an account, or nil when none is stored.
    ///
    /// - Parameter accountID: The account's id.
    /// - Returns: The stored key, or nil when no item exists.
    /// - Throws: `HSError.invalid` when the keychain cannot be read or the data is not UTF-8.
    public func secret(for accountID: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: accountID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw HSError.invalid(detail: "Could not read the saved key.")
        }
        guard let data = result as? Data, let secret = String(data: data, encoding: .utf8) else {
            throw HSError.invalid(detail: "Could not read the saved key.")
        }
        return secret
    }

    /// Stores a key for an account, replacing any previous item.
    ///
    /// - Parameters:
    ///   - secret: The API key.
    ///   - accountID: The account's id.
    /// - Throws: `HSError.invalid` when the keychain cannot be updated.
    public func setSecret(_ secret: String, for accountID: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: accountID,
        ]
        let deleteStatus = SecItemDelete(query as CFDictionary)
        guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
            throw HSError.invalid(detail: "Could not save the key.")
        }
        var attributes = query
        attributes[kSecValueData as String] = Data(secret.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw HSError.invalid(detail: "Could not save the key.")
        }
    }

    /// Removes the key stored for an account.
    ///
    /// - Parameter accountID: The account's id.
    /// - Throws: `HSError.invalid` when the keychain cannot be updated.
    public func removeSecret(for accountID: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: accountID,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw HSError.invalid(detail: "Could not remove the saved key.")
        }
    }
}

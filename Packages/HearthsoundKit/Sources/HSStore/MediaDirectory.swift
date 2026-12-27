// SPDX-License-Identifier: MPL-2.0
// MediaDirectory: the per-account cache directory for fetched audio files.
import Foundation

/// The per-account directory holding fetched audio files.
///
/// The directory lives at `<caches>/accounts/<accountID>/media/`. It is
/// emptied once at launch, its files have random names, and it is excluded
/// from backup; on iOS its files get first-user-authentication protection.
package struct MediaDirectory: Sendable {
    /// The media directory URL.
    package let url: URL

    /// Creates the media directory reference for an account.
    ///
    /// - Parameters:
    ///   - accountID: The account's id.
    ///   - cachesDirectory: The caches directory to place it under.
    package init(accountID: String, cachesDirectory: URL) {
        self.url = cachesDirectory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(accountID, isDirectory: true)
            .appendingPathComponent("media", isDirectory: true)
    }

    /// Creates the media directory reference under the user's caches directory.
    ///
    /// - Parameter accountID: The account's id.
    package init(accountID: String) {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.init(accountID: accountID, cachesDirectory: base)
    }

    /// Creates the directory, empties it, and marks it excluded from backup.
    ///
    /// Call once at launch for the active account.
    package func prepare() throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) {
            let existing = try fileManager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil
            )
            for item in existing {
                try? fileManager.removeItem(at: item)
            }
        } else {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        applyDirectoryAttributes()
    }

    /// Creates an empty file with a random name in the directory.
    ///
    /// - Returns: The new file's URL.
    /// - Throws: When the directory or file cannot be created.
    package func createFile() throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        let fileURL = url.appendingPathComponent(UUID().uuidString.lowercased())
        guard fileManager.createFile(atPath: fileURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        #if os(iOS)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: fileURL.path
        )
        #endif
        return fileURL
    }

    /// Removes the media directory and everything inside it, for sign-out.
    package func remove() {
        try? FileManager.default.removeItem(at: url)
    }

    /// Applies the directory attributes: backup exclusion and iOS file protection.
    private func applyDirectoryAttributes() {
        let fileManager = FileManager.default
        #if os(iOS)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
        var directory = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
    }
}

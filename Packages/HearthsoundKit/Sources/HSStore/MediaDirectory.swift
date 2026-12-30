// SPDX-License-Identifier: MPL-2.0
// MediaDirectory: the per-account cache directory for fetched audio files.
import Foundation

/// Directory and file attributes shared by the per-account cache folders.
///
/// Cache files are excluded from backup and, on iOS, get first-user-authentication protection so they
/// stay readable while the phone is locked.
package enum ProtectedDirectory {
    /// Marks a directory excluded from backup and, on iOS, readable after the first unlock.
    ///
    /// - Parameter url: The directory.
    package static func applyAttributes(to url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
        var directory = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
    }

    /// Creates a directory and applies the cache attributes.
    ///
    /// - Parameter url: The directory.
    /// - Throws: When the directory cannot be created.
    package static func create(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        applyAttributes(to: url)
    }

    /// Applies the cache protection to one file.
    ///
    /// - Parameter url: The file.
    package static func protectFile(at url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }
}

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
        ProtectedDirectory.applyAttributes(to: url)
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
        ProtectedDirectory.protectFile(at: fileURL)
        return fileURL
    }

    /// Removes the media directory and everything inside it, for sign-out.
    package func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

// SPDX-License-Identifier: MPL-2.0
// ProtectedDirectory: backup exclusion and iOS file protection shared by the account folders.
import Foundation

/// Directory and file attributes shared by the per-account cache and download folders.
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

    /// Applies the first-user-authentication protection to one file.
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

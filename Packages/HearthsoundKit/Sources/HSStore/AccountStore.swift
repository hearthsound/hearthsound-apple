// SPDX-License-Identifier: MPL-2.0
// AccountStore: the on-disk account list and the install id.
import Foundation
import HSModel
import HSTransport

/// The on-disk list of signed-in servers and the active account.
///
/// The list lives in `accounts.json` in the given directory. It stores no API
/// keys. A missing file is an empty list; unreadable JSON is logged and also
/// treated as empty, and the file is only replaced by the next save.
package actor AccountStore {
    /// The on-disk document.
    private struct File: Codable {
        var version: Int
        var installID: String
        var activeID: String?
        var accounts: [Account]
    }

    private let directory: URL
    private let log: HSLog
    private var state: File?

    /// Creates a store on a directory.
    ///
    /// - Parameters:
    ///   - directory: The directory holding `accounts.json`.
    ///   - log: The log for read and write failures.
    package init(directory: URL, log: HSLog = .live) {
        self.directory = directory
        self.log = log
    }

    /// The file's URL.
    private var fileURL: URL {
        directory.appendingPathComponent("accounts.json")
    }

    /// Reads the file and returns its accounts.
    ///
    /// A missing file returns an empty list. Unreadable JSON is logged and
    /// also returns an empty list without touching the file.
    ///
    /// - Returns: The stored accounts.
    @discardableResult
    package func load() -> [Account] {
        let loaded = readFromDisk()
        state = loaded
        return loaded.accounts
    }

    /// Whether the accounts file can be read now, or does not exist yet.
    ///
    /// False only when the file exists but cannot be read for lack of permission, as on a locked phone before the first unlock.
    package var isReadable: Bool {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        do {
            _ = try Data(contentsOf: url)
            return true
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            return false
        } catch {
            return true
        }
    }

    /// The stored accounts.
    package var accounts: [Account] {
        workingState().accounts
    }

    /// The active account, when one is recorded.
    package var active: Account? {
        let current = workingState()
        guard let activeID = current.activeID else { return nil }
        return current.accounts.first { $0.id == activeID }
    }

    /// The install id, eight lowercase hex characters, created once.
    package var installID: String {
        workingState().installID
    }

    /// The Subsonic client name for this install.
    package var clientName: String {
        "hearthsound-ios-\(installID)"
    }

    /// Saves an account, making it active when asked.
    ///
    /// An account with the same id is replaced. A new account with the user id of an existing
    /// account reuses that account's id and keeps both address lists: there is one account per
    /// server user. A pin carried by the saved account replaces the stored pin of the same
    /// address, and applies to every saved account on that server, because one certificate pin
    /// serves the whole server.
    ///
    /// - Parameters:
    ///   - account: The account to save.
    ///   - makeActive: Whether the account becomes the active one.
    /// - Returns: The saved account, with the reused id when one was reused.
    /// - Throws: When the file cannot be written.
    @discardableResult
    package func save(_ account: Account, makeActive: Bool = true) throws -> Account {
        var current = workingState()
        let savedIndex: Int
        if let index = current.accounts.firstIndex(where: { $0.id == account.id }) {
            current.accounts[index] = account
            savedIndex = index
        } else if let index = current.accounts.firstIndex(where: { $0.userID == account.userID }) {
            var kept = current.accounts[index].addresses
            for endpoint in account.addresses {
                if let at = kept.firstIndex(where: { $0.address == endpoint.address }) {
                    if let pin = endpoint.pinnedKeySHA256 {
                        kept[at].pinnedKeySHA256 = pin
                    }
                } else {
                    kept.append(endpoint)
                }
            }
            let merged = Account(
                id: current.accounts[index].id,
                address: account.address,
                userID: account.userID,
                username: account.username,
                displayName: account.displayName,
                keyID: account.keyID,
                isAdmin: account.isAdmin,
                canAcquire: account.canAcquire,
                canDownload: account.canDownload,
                pinnedKeySHA256: account.pinnedKeySHA256,
                serverVersion: account.serverVersion,
                addresses: kept
            )
            current.accounts[index] = merged
            savedIndex = index
        } else {
            current.accounts.append(account)
            savedIndex = current.accounts.count - 1
        }
        if let host = account.address.host, let pin = account.pinnedKeySHA256 {
            let port = TrustPolicy.port(of: account.address)
            for index in current.accounts.indices {
                for endpointIndex in current.accounts[index].addresses.indices {
                    let endpoint = current.accounts[index].addresses[endpointIndex]
                    if endpoint.address.host == host, TrustPolicy.port(of: endpoint.address) == port {
                        current.accounts[index].addresses[endpointIndex].pinnedKeySHA256 = pin
                    }
                }
            }
        }
        let saved = current.accounts[savedIndex]
        if makeActive {
            current.activeID = saved.id
        }
        try write(current)
        state = current
        return saved
    }

    /// Makes one saved account the active one.
    ///
    /// An id that is not in the list is ignored.
    ///
    /// - Parameter id: The account's id.
    /// - Throws: When the file cannot be written.
    package func setActive(id: String) throws {
        var current = workingState()
        guard current.accounts.contains(where: { $0.id == id }) else { return }
        current.activeID = id
        try write(current)
        state = current
    }

    /// Removes an account by id.
    ///
    /// - Parameter id: The account's id.
    /// - Throws: When the file cannot be written.
    package func remove(id: String) throws {
        var current = workingState()
        current.accounts.removeAll { $0.id == id }
        if current.activeID == id {
            current.activeID = nil
        }
        try write(current)
        state = current
    }

    /// Returns the in-memory state, reading the file once when needed.
    private func workingState() -> File {
        if let state {
            return state
        }
        let loaded = readFromDisk()
        state = loaded
        return loaded
    }

    /// Reads the file from disk, falling back to an empty document.
    private func readFromDisk() -> File {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return Self.empty()
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(File.self, from: data)
            guard decoded.version == 1 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            var fixed = decoded
            if fixed.installID.isEmpty {
                fixed.installID = Self.makeInstallID()
            }
            return fixed
        } catch {
            log.error("could not read the accounts file")
            return Self.empty()
        }
    }

    /// Writes the document atomically after ensuring the directory exists.
    private func write(_ file: File) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(file)
        try data.write(to: fileURL, options: .atomic)
    }

    /// An empty document with a fresh install id.
    private static func empty() -> File {
        File(version: 1, installID: makeInstallID(), activeID: nil, accounts: [])
    }

    /// Generates eight lowercase hex characters.
    private static func makeInstallID() -> String {
        let value = UInt32.random(in: UInt32.min...UInt32.max)
        return String(format: "%08x", value)
    }
}

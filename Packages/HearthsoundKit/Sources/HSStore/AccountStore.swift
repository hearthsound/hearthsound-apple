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
///
/// There is one account per username on a server. Saving an account replaces
/// any other one with the same login, and reading a file that holds several
/// keeps one of them. The ids of replaced accounts stay in ``replacedIDs``
/// until their key and files are deleted.
package actor AccountStore {
    /// The on-disk document.
    private struct File: Codable {
        var version: Int
        var installID: String
        var activeID: String?
        var accounts: [Account]
        /// The replaced accounts whose key and files are not deleted yet; missing in older files.
        var replacedIDs: [String]?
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

    /// The ids of replaced accounts whose key and files still have to be deleted.
    package var replacedIDs: [String] {
        workingState().replacedIDs ?? []
    }

    /// The install id, eight lowercase hex characters, created once.
    package var installID: String {
        workingState().installID
    }

    /// The Subsonic client name for this install.
    package var clientName: String {
        "hearthsound-ios-\(installID)"
    }

    /// The id ``save(_:makeActive:)`` stores an account under: its own, or that of the same server user.
    ///
    /// - Parameter account: The account to be saved.
    /// - Returns: The id its key belongs to.
    package func savedID(for account: Account) -> String {
        let accounts = workingState().accounts
        guard !accounts.contains(where: { $0.id == account.id }) else { return account.id }
        return accounts.first { $0.userID == account.userID }?.id ?? account.id
    }

    /// Saves an account, making it active when asked.
    ///
    /// An account with the same id is replaced. A new account with the user id of an existing
    /// account reuses that account's id and keeps both address lists: there is one account per
    /// server user. Another account with the same username on the same server is a login the
    /// server no longer knows by that user id, as after a reinstall: the saved account takes its
    /// place, and its id is added to ``replacedIDs``. A pin carried by the saved account replaces
    /// the stored pin of the same address, and applies to every saved account on that server,
    /// because one certificate pin serves the whole server.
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
        } else if let index = current.accounts.firstIndex(where: { Self.isSameLogin($0, account) }) {
            Self.markReplaced([current.accounts[index].id], by: account.id, in: &current)
            current.accounts[index] = account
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
        let others = current.accounts.filter { $0.id != saved.id && Self.isSameLogin($0, saved) }.map(\.id)
        Self.markReplaced(others, by: saved.id, in: &current)
        current.accounts.removeAll { others.contains($0.id) }
        current.replacedIDs?.removeAll { $0 == saved.id }
        if makeActive {
            current.activeID = saved.id
        }
        try write(current)
        state = current
        return saved
    }

    /// Saves changed fields of an account that is still in the list.
    ///
    /// An open session saves through this, so a late answer cannot bring back an account that was
    /// removed or replaced meanwhile.
    ///
    /// - Parameter account: The account to save.
    /// - Returns: The saved account, or nil when the list no longer holds it.
    /// - Throws: When the file cannot be written.
    package func update(_ account: Account) throws -> Account? {
        guard workingState().accounts.contains(where: { $0.id == account.id }) else { return nil }
        return try save(account, makeActive: false)
    }

    /// Forgets replaced accounts once their key and files are deleted.
    ///
    /// - Parameter ids: The ids of the deleted accounts.
    /// - Throws: When the file cannot be written.
    package func forgetReplaced(_ ids: [String]) throws {
        var current = workingState()
        current.replacedIDs?.removeAll { ids.contains($0) }
        try write(current)
        state = current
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
    ///
    /// Accounts with the same login are merged into one, and the file is written again when there were any.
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
            if Self.mergeSameLogins(in: &fixed) {
                do {
                    try write(fixed)
                } catch {
                    log.error("could not save the merged accounts")
                }
            }
            return fixed
        } catch {
            log.error("could not read the accounts file")
            return Self.empty()
        }
    }

    /// Keeps one account per login: the active one, or else the one saved last.
    ///
    /// - Parameter file: The document to change.
    /// - Returns: True when accounts were dropped.
    private static func mergeSameLogins(in file: inout File) -> Bool {
        let newestFirst = file.accounts.reversed()
        let preferred = newestFirst.filter { $0.id == file.activeID } + newestFirst.filter { $0.id != file.activeID }
        var kept: [Account] = []
        for account in preferred where !kept.contains(where: { isSameLogin($0, account) }) {
            kept.append(account)
        }
        let keptIDs = Set(kept.map(\.id))
        let dropped = file.accounts.map(\.id).filter { !keptIDs.contains($0) }
        guard !dropped.isEmpty else { return false }
        file.accounts.removeAll { !keptIDs.contains($0.id) }
        file.replacedIDs = (file.replacedIDs ?? []) + dropped
        return true
    }

    /// Notes accounts as replaced, and makes the new one active when one of them was.
    ///
    /// - Parameters:
    ///   - ids: The ids of the replaced accounts.
    ///   - newID: The id of the account that takes their place.
    ///   - file: The document to change.
    private static func markReplaced(_ ids: [String], by newID: String, in file: inout File) {
        guard !ids.isEmpty else { return }
        file.replacedIDs = (file.replacedIDs ?? []) + ids
        if let activeID = file.activeID, ids.contains(activeID) {
            file.activeID = newID
        }
    }

    /// Whether two accounts are the same username on the same server.
    ///
    /// - Parameters:
    ///   - first: One account.
    ///   - second: The other account.
    /// - Returns: True when the usernames match as on the server and the accounts share an address.
    private static func isSameLogin(_ first: Account, _ second: Account) -> Bool {
        guard foldedUsername(first.username) == foldedUsername(second.username) else { return false }
        let keys = Set(first.addresses.map { serverKey($0.address) })
        return second.addresses.contains { keys.contains(serverKey($0.address)) }
    }

    /// A username with its ASCII letters in lower case, the way the server compares usernames.
    private static func foldedUsername(_ username: String) -> String {
        String(username.map { $0.isASCII ? Character($0.lowercased()) : $0 })
    }

    /// The host, port and path of an address, which name one server whatever the scheme.
    private static func serverKey(_ address: URL) -> String {
        let path = address.path.split(separator: "/").joined(separator: "/")
        return "\(TrustPolicy.key(host: address.host ?? "", port: TrustPolicy.port(of: address)))/\(path)"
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

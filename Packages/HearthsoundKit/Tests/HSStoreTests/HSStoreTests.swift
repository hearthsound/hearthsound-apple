// SPDX-License-Identifier: MPL-2.0
// HSStoreTests: account persistence, id reuse, corrupt files, secret storage and media directories.
import Foundation
import GRDB
import HSModel
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// Creates a fresh temporary directory for a test.
private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("hs-store-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A sample account.
private func sampleAccount(
    id: String = "account-1",
    address: String = "http://192.168.1.5:4399",
    userID: String = "us_1",
    displayName: String = "Admin"
) throws -> Account {
    Account(
        id: id,
        address: try #require(URL(string: address)),
        userID: userID,
        username: "admin",
        displayName: displayName,
        keyID: "ak_1",
        isAdmin: true,
        canAcquire: true,
        canDownload: true,
        pinnedKeySHA256: nil,
        serverVersion: ServerVersion.minimum
    )
}

/// Waits for a semaphore signal, off the async context.
private func waitOnSemaphore(_ semaphore: DispatchSemaphore) {
    semaphore.wait()
}

@Suite("HSStore")
struct HSStoreTests {
    /// Checks the account round trip, active account and install id.
    @Test func accountRoundTrip() async throws {
        let directory = try makeTemporaryDirectory()
        let store = AccountStore(directory: directory, log: HSLog { _, _ in })
        #expect(await store.load().isEmpty)
        #expect(await store.accounts.isEmpty)
        #expect(await store.active == nil)
        let installID = await store.installID
        #expect(installID.count == 8)
        #expect(installID.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(await store.clientName == "hearthsound-ios-\(installID)")

        let account = try sampleAccount()
        let saved = try await store.save(account)
        #expect(saved == account)
        #expect(await store.accounts == [account])
        #expect(await store.active == account)

        let second = AccountStore(directory: directory, log: HSLog { _, _ in })
        let loaded = await second.load()
        #expect(loaded == [account])
        #expect(await second.active == account)
        #expect(await second.installID == installID)
        #expect(await second.clientName == "hearthsound-ios-\(installID)")

        let fileURL = directory.appendingPathComponent("accounts.json")
        let data = try Data(contentsOf: fileURL)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["version"] as? Int == 1)
        #expect(object["installID"] as? String == installID)
        #expect(object["activeID"] as? String == "account-1")
        #expect((object["accounts"] as? [Any])?.count == 1)
    }

    /// Checks a re-sign-in with the same address and user reuses the account id.
    @Test func resignInReusesID() async throws {
        let directory = try makeTemporaryDirectory()
        let store = AccountStore(directory: directory, log: HSLog { _, _ in })
        let first = try sampleAccount(id: "account-first", displayName: "Old Name")
        _ = try await store.save(first)

        let reSignIn = try sampleAccount(id: "account-new", displayName: "New Name")
        let saved = try await store.save(reSignIn)
        #expect(saved.id == "account-first")
        #expect(saved.displayName == "New Name")
        #expect(await store.accounts.count == 1)
        #expect(await store.accounts.first?.id == "account-first")
        #expect(await store.accounts.first?.displayName == "New Name")
        #expect(await store.active?.id == "account-first")

        // A different user on the same address is a separate account.
        let otherUser = try sampleAccount(id: "account-other", userID: "us_2")
        let otherSaved = try await store.save(otherUser)
        #expect(otherSaved.id == "account-other")
        #expect(await store.accounts.count == 2)
        #expect(await store.active?.id == "account-other")

        // Removing the active account clears the active id.
        try await store.remove(id: "account-other")
        let remaining = await store.accounts.map(\.id)
        #expect(remaining == ["account-first"])
        #expect(await store.active == nil)
    }

    /// Checks unreadable JSON loads empty and is only replaced by the next save.
    @Test func corruptFileIsLeftUntilSave() async throws {
        let directory = try makeTemporaryDirectory()
        let fileURL = directory.appendingPathComponent("accounts.json")
        let garbage = Data("{ not valid json".utf8)
        try garbage.write(to: fileURL)

        let store = AccountStore(directory: directory, log: HSLog { _, _ in })
        let loaded = await store.load()
        #expect(loaded.isEmpty)
        #expect(await store.active == nil)
        #expect(try Data(contentsOf: fileURL) == garbage)

        let account = try sampleAccount()
        _ = try await store.save(account)
        let data = try Data(contentsOf: fileURL)
        #expect(data != garbage)
        let decoded = try JSONDecoder().decode([String: AnyJSON].self, from: data)
        #expect(decoded["version"] == .number(1))

        // A missing file also loads empty.
        let missingStore = AccountStore(
            directory: directory.appendingPathComponent("missing"),
            log: HSLog { _, _ in }
        )
        #expect(await missingStore.load().isEmpty)
    }

    /// Checks the API key lives only in the secret store, never in the JSON.
    @Test func keyNeverAppearsInAccountFile() async throws {
        let directory = try makeTemporaryDirectory()
        let secretStore = MemorySecretStore()
        let account = try sampleAccount()
        let key = "hs_secret_canary_value"
        try secretStore.setSecret(key, for: account.id)
        #expect(try secretStore.secret(for: account.id) == key)

        let store = AccountStore(directory: directory, log: HSLog { _, _ in })
        _ = try await store.save(account)
        let text = try String(
            contentsOf: directory.appendingPathComponent("accounts.json"),
            encoding: .utf8
        )
        #expect(!text.contains(key))

        try secretStore.removeSecret(for: account.id)
        #expect(try secretStore.secret(for: account.id) == nil)
    }

    /// Checks the media directory empties once and creates random files.
    @Test func mediaDirectoryEmptiesAndCreatesFiles() throws {
        let caches = try makeTemporaryDirectory()
        let media = MediaDirectory(accountID: "account-1", cachesDirectory: caches)
        #expect(media.url.path.hasSuffix("/accounts/account-1/media"))

        try media.prepare()
        let stale = media.url.appendingPathComponent("stale.tmp")
        try Data("old".utf8).write(to: stale)
        try media.prepare()
        #expect(!FileManager.default.fileExists(atPath: stale.path))

        let first = try media.createFile()
        let second = try media.createFile()
        #expect(first != second)
        #expect(first.deletingLastPathComponent() == media.url)
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: second.path))
    }

    /// An account file written before address lists decodes to one endpoint at its address.
    @Test func oldAccountFileDecodesOneEndpoint() throws {
        let json = """
        {
          "id": "account-1",
          "address": "https://music.example.test",
          "userID": "us_1",
          "username": "admin",
          "displayName": "Admin",
          "keyID": "ak_1",
          "isAdmin": true,
          "canAcquire": true,
          "canDownload": true,
          "canUpload": false,
          "pinnedKeySHA256": "pin123",
          "serverVersion": {"major": 0, "minor": 7, "patch": 2}
        }
        """
        let account = try JSONDecoder().decode(Account.self, from: Data(json.utf8))
        #expect(account.addresses == [
            ServerEndpoint(address: URL(string: "https://music.example.test")!, pinnedKeySHA256: "pin123"),
        ])
        #expect(account.pinnedKeySHA256 == "pin123")
    }

    /// A database file another connection holds locked is kept, and the store runs in memory for this run.
    @Test func lockedDatabaseIsKeptAndRunsInMemory() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = try sampleAccount()
        let accountDirectory = directory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(account.id, isDirectory: true)
        try FileManager.default.createDirectory(at: accountDirectory, withIntermediateDirectories: true)
        let fileURL = accountDirectory.appendingPathComponent("library.sqlite")
        let locked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let locker = Thread {
            do {
                let queue = try DatabaseQueue(path: fileURL.path)
                try queue.writeWithoutTransaction { db in
                    try db.execute(sql: "BEGIN EXCLUSIVE")
                    locked.signal()
                    release.wait()
                    try db.execute(sql: "ROLLBACK")
                }
            } catch {
                locked.signal()
            }
        }
        locker.start()
        waitOnSemaphore(locked)
        let store = LibraryStore(accountID: account.id, supportDirectory: directory, log: HSLog { _, _ in })
        let inMemory = store.isInMemory
        let recreated = store.wasRecreated
        let exists = FileManager.default.fileExists(atPath: fileURL.path)
        store.close()
        release.signal()
        #expect(inMemory)
        #expect(!recreated)
        #expect(exists, "the locked database file was deleted")
    }

    /// A new account id for a saved user merges into that account and keeps both addresses.
    @Test func sameUserAtAnotherAddressMerges() async throws {
        let directory = try makeTemporaryDirectory()
        let store = AccountStore(directory: directory, log: HSLog { _, _ in })
        let first = try sampleAccount(id: "account-first", address: "http://192.168.1.5:4399")
        _ = try await store.save(first)
        let elsewhere = try sampleAccount(id: "account-again", address: "https://music.example.test")
        let merged = try await store.save(elsewhere)
        #expect(merged.id == "account-first")
        #expect(merged.address == elsewhere.address)
        #expect(merged.addresses.map(\.address) == [first.address, elsewhere.address])
        #expect(await store.accounts.map(\.id) == ["account-first"])

        // A different user on the same address is a separate account.
        let otherUser = try sampleAccount(id: "account-other", userID: "us_2")
        let otherSaved = try await store.save(otherUser)
        #expect(otherSaved.id == "account-other")
        #expect(await store.accounts.map(\.id) == ["account-first", "account-other"])
    }

    /// Merging a saved user at the same address with a new pin keeps it, and gives it to the other account on that server.
    @Test func saveKeepsANewPinForTheWholeServer() async throws {
        let directory = try makeTemporaryDirectory()
        let store = AccountStore(directory: directory, log: HSLog { _, _ in })
        let address = try #require(URL(string: "https://music.example.test"))
        let first = Account(
            id: "account-first",
            address: address,
            userID: "us_1",
            username: "admin",
            displayName: "Admin",
            keyID: "ak_1",
            isAdmin: true,
            canAcquire: true,
            canDownload: true,
            pinnedKeySHA256: "oldPin",
            serverVersion: ServerVersion.minimum
        )
        let second = Account(
            id: "account-second",
            address: address,
            userID: "us_2",
            username: "listener",
            displayName: "Listener",
            keyID: "ak_2",
            isAdmin: false,
            canAcquire: true,
            canDownload: true,
            pinnedKeySHA256: "oldPin",
            serverVersion: ServerVersion.minimum
        )
        _ = try await store.save(first)
        _ = try await store.save(second, makeActive: false)

        let again = Account(
            id: "account-new",
            address: address,
            userID: "us_1",
            username: "admin",
            displayName: "Admin",
            keyID: "ak_3",
            isAdmin: true,
            canAcquire: true,
            canDownload: true,
            pinnedKeySHA256: "newPin",
            serverVersion: ServerVersion.minimum
        )
        let merged = try await store.save(again, makeActive: false)
        #expect(merged.id == "account-first")
        #expect(merged.pinnedKeySHA256 == "newPin")
        let accounts = await store.accounts
        #expect(accounts.first { $0.id == "account-first" }?.pinnedKeySHA256 == "newPin")
        #expect(accounts.first { $0.id == "account-second" }?.pinnedKeySHA256 == "newPin")
    }

    /// Making another saved account active changes the active id, and an unknown id is ignored.
    @Test func setActiveChoosesSavedAccount() async throws {
        let directory = try makeTemporaryDirectory()
        let store = AccountStore(directory: directory, log: HSLog { _, _ in })
        let first = try sampleAccount(id: "account-first")
        _ = try await store.save(first)
        let second = try sampleAccount(id: "account-second", userID: "us_2")
        _ = try await store.save(second, makeActive: false)
        #expect(await store.active?.id == "account-first")

        try await store.setActive(id: "account-second")
        #expect(await store.active?.id == "account-second")
        let reopened = AccountStore(directory: directory, log: HSLog { _, _ in })
        #expect(await reopened.active?.id == "account-second")

        try await store.setActive(id: "account-missing")
        #expect(await store.active?.id == "account-second")
    }

    /// Signing in again at another address of the same server keeps the stored address list.
    @Test func resignInKeepsAddressList() async throws {
        let directory = try makeTemporaryDirectory()
        let store = AccountStore(directory: directory, log: HSLog { _, _ in })
        let first = try sampleAccount()
        _ = try await store.save(first)
        let secondAddress = URL(string: "https://away.example.test")!
        let again = Account(
            id: "account-new",
            address: secondAddress,
            userID: first.userID,
            username: first.username,
            displayName: first.displayName,
            keyID: first.keyID,
            isAdmin: true,
            canAcquire: true,
            canDownload: true,
            serverVersion: .minimum,
            addresses: [
                first.addresses[0],
                ServerEndpoint(address: secondAddress),
            ]
        )
        let saved = try await store.save(again)
        #expect(saved.id == first.id)
        #expect(saved.address == secondAddress)
        #expect(saved.addresses.map(\.address) == [first.address, secondAddress])
        #expect(await store.accounts.count == 1)
    }
}

/// A minimal JSON value used to inspect the account file.
private enum AnyJSON: Decodable, Equatable {
    case number(Double)
    case string(String)
    case bool(Bool)
    case null
    case array([AnyJSON])
    case object([String: AnyJSON])

    /// Decodes any JSON value.
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([AnyJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: AnyJSON].self))
        }
    }
}

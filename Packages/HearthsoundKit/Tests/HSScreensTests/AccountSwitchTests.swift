// SPDX-License-Identifier: MPL-2.0
// AccountSwitchTests: switching between saved accounts, adding one and signing out to the saved list.
import Foundation
import HSModel
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// A session response body for one user.
private func sessionBody(id: String, username: String, displayName: String, isAdmin: Bool) -> String {
    """
    {
      "credential": "apiKey",
      "user": {
        "id": "\(id)",
        "username": "\(username)",
        "displayName": "\(displayName)",
        "isAdmin": \(isAdmin),
        "permissions": {"acquire": true, "download": true, "upload": false},
        "createdAt": 1,
        "updatedAt": 2
      }
    }
    """
}

/// A login success body for one user.
private func loginBody(id: String, username: String, displayName: String, isAdmin: Bool) -> String {
    """
    {
      "csrfToken": "csrf123",
      "expiresAt": 1700000000000,
      "user": {
        "id": "\(id)",
        "username": "\(username)",
        "displayName": "\(displayName)",
        "isAdmin": \(isAdmin),
        "permissions": {"acquire": true, "download": true, "upload": false},
        "createdAt": 1,
        "updatedAt": 2
      }
    }
    """
}

/// The keys and the stub handler of the two test users.
private enum AccountFixture {
    static let keyA = "hs_key_a"
    static let keyB = "hs_key_b"
    static let newKeyA = "hs_new_a_key"

    /// Builds the stub handler answering both users, sign-in, key creation and the event stream.
    ///
    /// - Parameters:
    ///   - slowLogout: Whether the logout answer waits 300 milliseconds.
    ///   - slowRevoke: Whether deleting a key waits 300 milliseconds.
    /// - Returns: The handler for `ScreensHarness`.
    static func handler(
        slowLogout: @escaping @Sendable () -> Bool = { false },
        slowRevoke: @escaping @Sendable () -> Bool = { false }
    ) -> @Sendable (StubRequest) -> StubResponse {
        { request in
            let path = request.path
            if path.hasSuffix("/rest/getOpenSubsonicExtensions") {
                return json(#"{"subsonic-response":{"status":"ok","type":"hearthsound","serverVersion":"0.7.2"}}"#)
            }
            if path.hasSuffix("/api/v1/setup") {
                return json(#"{"required":false}"#)
            }
            if path.hasSuffix("/api/v1/auth/login") {
                let body = String(decoding: request.body, as: UTF8.self)
                let listener = body.contains("listener")
                let answer = listener
                    ? loginBody(id: "us_2", username: "listener", displayName: "Listener", isAdmin: false)
                    : loginBody(id: "us_1", username: "admin", displayName: "Admin", isAdmin: true)
                return StubResponse.data(
                    Data(answer.utf8),
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "hs_session=sess123; Path=/; HttpOnly",
                    ]
                )
            }
            if path.hasSuffix("/api/v1/me/api-keys"), request.method == "POST" {
                return json(
                    #"{"id":"ak_new","name":"Hearthsound on iPhone","prefix":"hs_new","createdAt":1700000000001,"secret":"hs_new_a_key"}"#,
                    status: 201
                )
            }
            if path.hasSuffix("/api/v1/auth/logout") {
                if slowLogout() {
                    return StubResponse.chunks([.init(Data("".utf8), delay: .milliseconds(300))])
                }
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            }
            if path.hasSuffix("/api/v1/auth/session") {
                switch request.header("authorization") {
                case "Bearer \(keyA)", "Bearer \(newKeyA)":
                    return json(sessionBody(id: "us_1", username: "admin", displayName: "Admin", isAdmin: true))
                case "Bearer \(keyB)":
                    return json(sessionBody(id: "us_2", username: "listener", displayName: "Listener", isAdmin: false))
                default:
                    return json(
                        #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated"}"#,
                        status: 401,
                        headers: ["Content-Type": "application/problem+json"]
                    )
                }
            }
            if path.hasSuffix("/api/v1/system/info") {
                return json(systemInfoJSON())
            }
            if path.hasSuffix("/api/v1/events") {
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([.init(Data(": keepalive\n\n".utf8), delay: .seconds(10))])
                )
            }
            if request.method == "DELETE", path.hasPrefix("/api/v1/me/api-keys/") {
                if slowRevoke() {
                    return StubResponse.chunks([.init(Data("".utf8), delay: .milliseconds(1500))], status: 204)
                }
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            }
            if path.hasSuffix("/rest/getSong") {
                return restEnvelope(
                    #""song":{"id":"tr_1","title":"Stored","contentType":"audio/flac","suffix":"flac","size":123,"duration":120,"hearthsound":{"availability":"local","inLibrary":true}}"#
                )
            }
            if path.hasSuffix("/rest/stream") {
                return StubResponse.data(
                    Data(repeating: 1, count: 1024),
                    status: 200,
                    headers: ["Content-Type": "audio/flac"]
                )
            }
            return restEnvelope("")
        }
    }
}

/// A secret store whose reads can be made to fail for chosen accounts.
private final class FailingSecretStore: SecretStore, @unchecked Sendable {
    /// The error reading a key raises.
    enum Failure: Error {
        /// The key could not be read.
        case unreadable
    }

    /// The keys kept when readable.
    private let inner = MemorySecretStore()
    private let lock = NSLock()
    private var unreadable: Set<String> = []

    /// Marks an account's key as unreadable.
    ///
    /// - Parameter accountID: The account's id.
    func makeUnreadable(_ accountID: String) {
        lock.withLock { _ = unreadable.insert(accountID) }
    }

    /// Returns the stored key, or throws for an account marked unreadable.
    func secret(for accountID: String) throws -> String? {
        if lock.withLock({ unreadable.contains(accountID) }) {
            throw Failure.unreadable
        }
        return try inner.secret(for: accountID)
    }

    /// Stores a key.
    func setSecret(_ secret: String, for accountID: String) throws {
        try inner.setSecret(secret, for: accountID)
    }

    /// Removes a key.
    func removeSecret(for accountID: String) throws {
        try inner.removeSecret(for: accountID)
    }
}

@Suite("Account Switch")
struct AccountSwitchTests {
    /// Seeds two saved accounts, the first active, with their keys.
    @MainActor
    private func seed(_ harness: ScreensHarness, secrets: any SecretStore? = nil) async throws -> (Account, Account) {
        let store = AccountStore(directory: harness.supportDirectory, log: HSLog { _, _ in })
        let first = Account(
            id: "account-a",
            address: harness.server.baseURL,
            userID: "us_1",
            username: "admin",
            displayName: "Admin",
            keyID: "ak_a",
            isAdmin: true,
            canAcquire: true,
            canDownload: true,
            serverVersion: .minimum
        )
        let second = Account(
            id: "account-b",
            address: harness.server.baseURL,
            userID: "us_2",
            username: "listener",
            displayName: "Listener",
            keyID: "ak_b",
            isAdmin: false,
            canAcquire: true,
            canDownload: true,
            serverVersion: .minimum
        )
        _ = try await store.save(first)
        _ = try await store.save(second, makeActive: false)
        let vault: any SecretStore = secrets ?? harness.secrets
        try vault.setSecret(AccountFixture.keyA, for: first.id)
        try vault.setSecret(AccountFixture.keyB, for: second.id)
        return (first, second)
    }

    /// Builds an app over the harness with one set of fake transfers per account and a refresh counter.
    @MainActor
    private func makeApp(
        _ harness: ScreensHarness,
        secrets: any SecretStore? = nil,
        scheduled: Locked<Int> = Locked(0)
    ) -> AppModel {
        let transfers = Locked<[String: FakeTransfers]>([:])
        var deps = AppDependencies(
            engine: harness.engine,
            session: harness.session,
            media: harness.media,
            secrets: secrets ?? harness.secrets,
            supportDirectory: harness.supportDirectory,
            cachesDirectory: harness.cachesDirectory,
            keyName: "Hearthsound on iPhone",
            localNetworkAccess: { _, _ in .notBlocked },
            networkChanges: harness.dependencies.networkChanges,
            scheduleRefresh: { scheduled.update { $0 += 1 } }
        )
        deps.makeTransfers = { accountID, _, _ in
            transfers.update { map in
                if let existing = map[accountID] { return existing }
                let created = FakeTransfers()
                map[accountID] = created
                return created
            }
        }
        return AppModel(dependencies: deps)
    }

    /// Waits until a session sent its first account refresh, its system info and its event stream.
    @MainActor
    private func waitUntilStarted(_ harness: ScreensHarness, key: String) async {
        await poll {
            let bearer = "Bearer \(key)"
            let mine = harness.server.requests.filter { $0.header("authorization") == bearer }
            return mine.contains { $0.path == "/api/v1/auth/session" }
                && mine.contains { $0.path == "/api/v1/system/info" }
                && mine.contains { $0.path == "/api/v1/events" }
        }
    }

    /// Switches from one account to the other and back: the keys stay apart and engine events reach the new session only.
    @MainActor
    @Test func switchBetweenAccountsKeepsKeysAndAudioApart() async throws {
        let harness = try ScreensHarness(handler: AccountFixture.handler())
        defer { harness.shutdown() }
        _ = try await seed(harness)
        let model = makeApp(harness)
        model.sceneBecameActive()
        model.start()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        guard case .signedIn(let sessionA) = model.state else {
            Issue.record("expected signed in")
            return
        }
        await poll { sessionA.connectionStatus == .online }
        await waitUntilStarted(harness, key: AccountFixture.keyA)
        #expect(model.accounts.map(\.id) == ["account-a", "account-b"])

        // Switching to the account that is already open does nothing.
        let same = await model.switchAccount(to: "account-a")
        #expect(same)
        if case .signedIn(let still) = model.state {
            #expect(still === sessionA)
        } else {
            Issue.record("expected the same session")
        }

        let before = harness.server.requests.count
        let switched = await model.switchAccount(to: "account-b")
        #expect(switched)
        await poll {
            if case .signedIn(let session) = model.state {
                return session.account.id == "account-b"
            }
            return false
        }
        guard case .signedIn(let sessionB) = model.state else {
            Issue.record("expected signed in")
            return
        }
        await waitUntilStarted(harness, key: AccountFixture.keyB)
        #expect(sessionB.account.userID == "us_2")

        // Every request after the switch carries the new account's key only.
        let later = harness.server.requests[before...]
        let keys = Set(later.compactMap { $0.header("authorization") })
        #expect(!keys.isEmpty)
        #expect(keys.allSatisfy { $0 == "Bearer \(AccountFixture.keyB)" }, "requests carried \(keys)")

        // Engine events reach the new session only.
        let song = Song(id: "tr_1", title: "One", artists: [], duration: 30, availability: .local)
        sessionB.playback.play([song], startingAt: 0)
        await poll { harness.engine.loadRecords.count == 1 }
        let token = try #require(harness.engine.loadRecords.first).item.token
        harness.engine.emit(.playing, token: token)
        await poll { sessionB.playback.phase == .playing }
        #expect(sessionA.playback.phase != .playing)

        // Switching back opens the first account again with its own key.
        let back = await model.switchAccount(to: "account-a")
        #expect(back)
        await poll {
            if case .signedIn(let session) = model.state {
                return session.account.id == "account-a" && session !== sessionA
            }
            return false
        }
        guard case .signedIn(let sessionA2) = model.state else {
            Issue.record("expected signed in")
            return
        }
        #expect(sessionA2.account.keyID == "ak_a")
        #expect(sessionA2.playback.phase == .idle)
        #expect(try harness.secrets.secret(for: "account-a") == AccountFixture.keyA)
    }

    /// A switch during Sign Out is refused, and Connect after Sign Out lists the other account, which opens when picked.
    @MainActor
    @Test func signOutListsSavedAccountsAndPickingOpensOne() async throws {
        let slow = Locked(false)
        let harness = try ScreensHarness(handler: AccountFixture.handler(slowRevoke: { slow.get() }))
        defer { harness.shutdown() }
        _ = try await seed(harness)
        let model = makeApp(harness)
        model.sceneBecameActive()
        model.start()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        guard case .signedIn(let sessionA) = model.state else {
            Issue.record("expected signed in")
            return
        }
        await poll { sessionA.connectionStatus == .online }
        await waitUntilStarted(harness, key: AccountFixture.keyA)

        slow.set(true)
        let signingOut = Task { await sessionA.signOut() }
        await poll { sessionA.isSigningOut }
        let refused = await model.switchAccount(to: "account-b")
        #expect(!refused)
        if case .signedIn(let still) = model.state {
            #expect(still === sessionA)
        } else {
            Issue.record("expected the signing-out session to stay")
        }
        await signingOut.value
        await poll {
            if case .signedOut = model.state { return true }
            return false
        }
        guard case .signedOut(let connect) = model.state else {
            Issue.record("expected signed out")
            return
        }
        #expect(model.accounts.map(\.id) == ["account-b"])
        #expect(connect.savedAccounts.map(\.id) == ["account-b"])

        let picked = await connect.onSelectAccount?("account-b") ?? false
        #expect(picked)
        await poll {
            if case .signedIn(let session) = model.state {
                return session.account.id == "account-b"
            }
            return false
        }
    }

    /// Two quick switches end at the first choice: the second is refused while the first opens.
    @MainActor
    @Test func quickSwitchEndsAtTheFirstChoice() async throws {
        let harness = try ScreensHarness(handler: AccountFixture.handler())
        defer { harness.shutdown() }
        _ = try await seed(harness)
        let model = makeApp(harness)
        model.sceneBecameActive()
        model.start()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        await waitUntilStarted(harness, key: AccountFixture.keyA)

        let first = await model.switchAccount(to: "account-b")
        let second = await model.switchAccount(to: "account-a")
        #expect(first)
        #expect(!second)
        await poll {
            if case .signedIn(let session) = model.state { return session.account.id == "account-b" }
            return false
        }
        try? await Task.sleep(for: .milliseconds(100))
        if case .signedIn(let session) = model.state {
            #expect(session.account.id == "account-b")
        } else {
            Issue.record("expected signed in to the first choice")
        }
    }

    /// An address check of the closed account that answers after the switch leaves the new account active on disk.
    @MainActor
    @Test func closedAddressCheckLeavesNewAccountActive() async throws {
        let harness = try ScreensHarness(handler: AccountFixture.handler())
        defer { harness.shutdown() }
        _ = try await seed(harness)
        let model = makeApp(harness)
        model.sceneBecameActive()
        model.start()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        guard case .signedIn(let sessionA) = model.state else {
            Issue.record("expected signed in")
            return
        }
        await waitUntilStarted(harness, key: AccountFixture.keyA)

        let switched = await model.switchAccount(to: "account-b")
        #expect(switched)
        await poll {
            if case .signedIn(let session) = model.state { return session.account.id == "account-b" }
            return false
        }
        await waitUntilStarted(harness, key: AccountFixture.keyB)

        // The closed account's address check answers now: nothing of it reaches the store.
        let alt = URL(string: "http://127.0.0.1:\(harness.server.port)/alt")!
        let failure = await sessionA.addAddress(alt, pinnedKey: nil)
        #expect(failure == nil)
        let disk = AccountStore(directory: harness.supportDirectory, log: HSLog { _, _ in })
        #expect(await disk.active?.id == "account-b")
        let storedA = await disk.accounts.first { $0.id == "account-a" }
        #expect(storedA?.addresses.count == 1)
    }

    /// A key that cannot be read keeps the open account.
    @MainActor
    @Test func unreadableKeyKeepsOpenAccount() async throws {
        let harness = try ScreensHarness(handler: AccountFixture.handler())
        defer { harness.shutdown() }
        let vault = FailingSecretStore()
        _ = try await seed(harness, secrets: vault)
        vault.makeUnreadable("account-b")
        let model = makeApp(harness, secrets: vault)
        model.sceneBecameActive()
        model.start()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        guard case .signedIn(let sessionA) = model.state else {
            Issue.record("expected signed in")
            return
        }
        let switched = await model.switchAccount(to: "account-b")
        #expect(!switched)
        if case .signedIn(let still) = model.state {
            #expect(still === sessionA)
        } else {
            Issue.record("expected the open account to stay")
        }
        let disk = AccountStore(directory: harness.supportDirectory, log: HSLog { _, _ in })
        #expect(await disk.active?.id == "account-a")
    }

    /// Adding a saved account again replaces its key and revokes the old key with the new one.
    @MainActor
    @Test func addingSavedAccountReplacesKeyAndRevokesOld() async throws {
        let harness = try ScreensHarness(handler: AccountFixture.handler())
        defer { harness.shutdown() }
        _ = try await seed(harness)
        let model = makeApp(harness)
        model.sceneBecameActive()
        model.start()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        guard case .signedIn(let sessionA) = model.state else {
            Issue.record("expected signed in")
            return
        }
        await waitUntilStarted(harness, key: AccountFixture.keyA)

        let add = model.makeAddAccountModel()
        #expect(add.savedAccounts.isEmpty)
        add.address = "http://127.0.0.1:\(harness.server.port)"
        add.connect()
        await poll { add.phase == .signingIn }
        let signIn = try #require(add.signIn)
        signIn.username = "admin"
        signIn.password = "secret-password"
        signIn.signIn()

        await poll {
            if case .signedIn(let session) = model.state { return session.account.keyID == "ak_new" }
            return false
        }
        guard case .signedIn(let newSession) = model.state else {
            Issue.record("expected the new session")
            return
        }
        #expect(newSession !== sessionA)
        #expect(newSession.account.id == "account-a")
        #expect(try harness.secrets.secret(for: "account-a") == AccountFixture.newKeyA)
        let disk = AccountStore(directory: harness.supportDirectory, log: HSLog { _, _ in })
        #expect(await disk.accounts.map(\.id) == ["account-a", "account-b"])
        #expect(await disk.active?.id == "account-a")
        #expect(await disk.active?.keyID == "ak_new")

        await poll {
            harness.server.requests.contains {
                $0.method == "DELETE" && $0.path == "/api/v1/me/api-keys/ak_a"
            }
        }
        let revoke = try #require(harness.server.requests.first {
            $0.method == "DELETE" && $0.path == "/api/v1/me/api-keys/ak_a"
        })
        #expect(revoke.header("authorization") == "Bearer \(AccountFixture.newKeyA)")
    }

    /// Seeds an account whose server was reinstalled, with a download on the phone, and opens it.
    ///
    /// - Parameter harness: The harness; its server knows the same username by another user id.
    /// - Returns: The app, the account's download file and its Add Account model on the sign-in form.
    @MainActor
    private func openOutdatedAccount(_ harness: ScreensHarness) async throws -> (AppModel, URL, ConnectModel) {
        let store = AccountStore(directory: harness.supportDirectory, log: HSLog { _, _ in })
        _ = try await store.save(
            sampleAccount(id: "account-old", address: harness.server.baseURL, keyID: "ak_old", userID: "us_old")
        )
        try harness.secrets.setSecret("hs_dead_key", for: "account-old")
        let downloads = harness.supportDirectory.appendingPathComponent("accounts/account-old/downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let download = downloads.appendingPathComponent("song.flac")
        try Data(count: 100).write(to: download)

        let model = makeApp(harness)
        model.sceneBecameActive()
        model.start()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        let add = model.makeAddAccountModel()
        add.address = "http://127.0.0.1:\(harness.server.port)"
        add.connect()
        await poll { add.phase == .signingIn }
        let signIn = try #require(add.signIn)
        signIn.username = "admin"
        signIn.password = "secret-password"
        return (model, download, add)
    }

    /// Signing in again after the server was reinstalled leaves one account and deletes the old one's key and downloads.
    @MainActor
    @Test func signInAfterReinstallReplacesAccountAndItsFiles() async throws {
        let harness = try ScreensHarness(handler: AccountFixture.handler())
        defer { harness.shutdown() }
        let (model, download, add) = try await openOutdatedAccount(harness)
        add.signIn?.signIn()
        await poll {
            if case .signedIn(let session) = model.state { return session.account.userID == "us_1" }
            return false
        }
        #expect(model.accounts.map(\.userID) == ["us_1"])
        #expect(!FileManager.default.fileExists(atPath: download.path))
        #expect(try harness.secrets.secret(for: "account-old") == nil)
        let id = try #require(model.accounts.first?.id)
        #expect(try harness.secrets.secret(for: id) == AccountFixture.newKeyA)
        let disk = AccountStore(directory: harness.supportDirectory, log: HSLog { _, _ in })
        #expect(await disk.active?.id == id)
        #expect(await disk.replacedIDs.isEmpty)
    }

    /// A sign-in whose key cannot be stored replaces nothing: the old account keeps its key and downloads,
    /// and the account file is not written at any point.
    @MainActor
    @Test func failedSignInKeepsTheAccountItWouldReplace() async throws {
        let harness = try ScreensHarness(handler: AccountFixture.handler())
        defer { harness.shutdown() }
        let (model, download, add) = try await openOutdatedAccount(harness)
        let file = harness.supportDirectory.appendingPathComponent("accounts.json").path
        let before = try FileManager.default.attributesOfItem(atPath: file)[.systemFileNumber] as? Int
        harness.secrets.failsOnSet = true
        add.signIn?.signIn()
        await poll { add.signIn?.error == .keyNotSaved }
        #expect(add.signIn?.error == .keyNotSaved)
        #expect(try FileManager.default.attributesOfItem(atPath: file)[.systemFileNumber] as? Int == before)

        let disk = AccountStore(directory: harness.supportDirectory, log: HSLog { _, _ in })
        #expect(await disk.accounts.map(\.id) == ["account-old"])
        #expect(await disk.active?.id == "account-old")
        #expect(await disk.replacedIDs.isEmpty)
        #expect(try harness.secrets.secret(for: "account-old") == "hs_dead_key")
        #expect(FileManager.default.fileExists(atPath: download.path))
        #expect(model.accounts.map(\.id) == ["account-old"])
    }

    /// A sign-in whose account cannot be saved puts the key from before back.
    @MainActor
    @Test func failedAccountSaveKeepsTheOldKey() async throws {
        let harness = try ScreensHarness(handler: AccountFixture.handler())
        defer { harness.shutdown() }
        _ = try await seed(harness)
        let model = makeApp(harness)
        model.sceneBecameActive()
        model.start()
        await waitUntilStarted(harness, key: AccountFixture.keyA)
        let add = model.makeAddAccountModel()
        add.address = "http://127.0.0.1:\(harness.server.port)"
        add.connect()
        await poll { add.phase == .signingIn }
        let signIn = try #require(add.signIn)
        signIn.username = "admin"
        signIn.password = "secret-password"

        let folder = harness.supportDirectory.path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        signIn.signIn()
        await poll { signIn.error == .keyNotSaved }
        #expect(signIn.error == .keyNotSaved)
        #expect(try harness.secrets.secret(for: "account-a") == AccountFixture.keyA)
        #expect(model.accounts.map(\.id) == ["account-a", "account-b"])
    }

    /// An account that the open one replaced by taking over its address cannot be opened again.
    @MainActor
    @Test func replacedAccountCannotBeOpened() async throws {
        let harness = try ScreensHarness(handler: AccountFixture.handler())
        defer { harness.shutdown() }
        let shared = try #require(URL(string: "http://localhost:\(harness.server.port)"))
        let store = AccountStore(directory: harness.supportDirectory, log: HSLog { _, _ in })
        _ = try await store.save(sampleAccount(id: "account-old", address: shared, keyID: "ak_old", userID: "us_old"))
        _ = try await store.save(
            sampleAccount(id: "account-new", address: harness.server.baseURL, keyID: "ak_a", userID: "us_1")
        )
        try harness.secrets.setSecret("hs_dead_key", for: "account-old")
        try harness.secrets.setSecret(AccountFixture.keyA, for: "account-new")
        let model = makeApp(harness)
        model.sceneBecameActive()
        model.start()
        await waitUntilStarted(harness, key: AccountFixture.keyA)
        guard case .signedIn(let session) = model.state else {
            Issue.record("expected signed in")
            return
        }
        #expect(model.accounts.map(\.id) == ["account-old", "account-new"])

        #expect(await session.addAddress(shared, pinnedKey: nil) == nil)
        #expect(await !model.switchAccount(to: "account-old"))
        #expect(model.accounts.map(\.id) == ["account-new"])
        #expect(!model.isSwitchingAccount)
        if case .signedIn(let still) = model.state {
            #expect(still === session)
        } else {
            Issue.record("expected the open account to stay")
        }
    }

    /// Closing the Add Account sheet during a slow sign-in switches nothing and revokes the new key.
    @MainActor
    @Test func closingAddAccountDuringSignInSwitchesNothing() async throws {
        let slow = Locked(false)
        let harness = try ScreensHarness(handler: AccountFixture.handler(slowLogout: { slow.get() }))
        defer { harness.shutdown() }
        _ = try await seed(harness)
        let model = makeApp(harness)
        model.sceneBecameActive()
        model.start()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        guard case .signedIn(let sessionA) = model.state else {
            Issue.record("expected signed in")
            return
        }
        await waitUntilStarted(harness, key: AccountFixture.keyA)

        slow.set(true)
        let add = model.makeAddAccountModel()
        add.address = "http://127.0.0.1:\(harness.server.port)"
        add.connect()
        await poll { add.phase == .signingIn }
        let signIn = try #require(add.signIn)
        signIn.username = "admin"
        signIn.password = "secret-password"
        signIn.signIn()
        // The key exists on the server; the slow logout is still on its way when the sheet closes.
        await poll { harness.server.requests.contains { $0.path == "/api/v1/auth/logout" } }
        add.stop()
        await poll {
            harness.server.requests.contains {
                $0.method == "DELETE" && $0.path == "/api/v1/me/api-keys/ak_new"
            }
        }
        if case .signedIn(let still) = model.state {
            #expect(still === sessionA)
        } else {
            Issue.record("expected the open account to stay")
        }
        #expect(try harness.secrets.secret(for: "account-a") == AccountFixture.keyA)
        let disk = AccountStore(directory: harness.supportDirectory, log: HSLog { _, _ in })
        #expect(await disk.accounts.map(\.id) == ["account-a", "account-b"])
        #expect(await disk.active?.keyID == "ak_a")
    }

    /// A slow revocation of a replaced key does not hold up the next switch.
    @MainActor
    @Test func switchDoesNotWaitForRevocation() async throws {
        let slow = Locked(false)
        let harness = try ScreensHarness(handler: AccountFixture.handler(slowRevoke: { slow.get() }))
        defer { harness.shutdown() }
        _ = try await seed(harness)
        let model = makeApp(harness)
        model.sceneBecameActive()
        model.start()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        await waitUntilStarted(harness, key: AccountFixture.keyA)

        // Sign in again to the active account: its old key is revoked slowly.
        slow.set(true)
        let add = model.makeAddAccountModel()
        add.address = "http://127.0.0.1:\(harness.server.port)"
        add.connect()
        await poll { add.phase == .signingIn }
        let signIn = try #require(add.signIn)
        signIn.username = "admin"
        signIn.password = "secret-password"
        signIn.signIn()
        await poll {
            if case .signedIn(let session) = model.state { return session.account.keyID == "ak_new" }
            return false
        }

        // The switch completes quickly, although the revocation is still on its way.
        let switched = await model.switchAccount(to: "account-b")
        #expect(switched)
        await poll(timeout: 1) {
            if case .signedIn(let session) = model.state { return session.account.id == "account-b" }
            return false
        }
        if case .signedIn(let session) = model.state {
            #expect(session.account.id == "account-b")
        } else {
            Issue.record("expected signed in to the second account")
        }
        await poll {
            harness.server.requests.contains {
                $0.method == "DELETE" && $0.path == "/api/v1/me/api-keys/ak_a"
            }
        }
        #expect(harness.server.requests.contains {
            $0.method == "DELETE" && $0.path == "/api/v1/me/api-keys/ak_a"
        })
    }

    /// A switch while no scene is active starts no events and schedules the background refresh.
    @MainActor
    @Test func backgroundSwitchStartsNoEventsAndSchedulesRefresh() async throws {
        let harness = try ScreensHarness(handler: AccountFixture.handler())
        defer { harness.shutdown() }
        _ = try await seed(harness)
        let library = LibraryStore(
            accountID: "account-b",
            supportDirectory: harness.supportDirectory,
            log: HSLog { _, _ in }
        )
        let song = Song(id: "tr_1", title: "One", artists: [], duration: 30, availability: .local)
        try await library.saveDownloadSource(key: "liked", songs: [song])
        library.close()
        let scheduled = Locked(0)
        let model = makeApp(harness, scheduled: scheduled)
        model.start()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        #expect(scheduled.get() == 0)

        let switched = await model.switchAccount(to: "account-b")
        #expect(switched)
        await poll {
            if case .signedIn(let session) = model.state { return session.account.id == "account-b" }
            return false
        }
        await poll { scheduled.get() >= 1 }
        #expect(scheduled.get() >= 1)
        #expect(!harness.server.requests.contains { $0.path == "/api/v1/events" })
    }
}

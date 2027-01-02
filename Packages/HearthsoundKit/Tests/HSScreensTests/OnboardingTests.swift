// SPDX-License-Identifier: MPL-2.0
// OnboardingTests: sign-in by password and API key, wrong password, rate limits
// and the full AppModel connect-to-session flow.
import Foundation
import HSModel
import HSNativeAPI
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import Testing

@Suite("Onboarding")
struct OnboardingTests {
    /// Checks a network change does not wake the session before it started.
    @MainActor
    @Test func networkChangeBeforeStartDoesNothing() async throws {
        let harness = try ScreensHarness(handler: Self.makeHandler())
        defer { harness.shutdown() }
        let account = Account(
            id: "account-1",
            address: harness.server.baseURL,
            userID: "us_1",
            username: "admin",
            displayName: "Admin",
            keyID: "ak_1",
            isAdmin: true,
            canAcquire: true,
            canDownload: true,
            pinnedKeySHA256: nil,
            serverVersion: .minimum
        )
        let session = SessionModel(
            account: account,
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        session.networkChanged(NetworkPath(isSatisfied: true, isExpensive: false))
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.server.requests.isEmpty)
    }

    /// Checks that a locked first launch keeps the network monitor running for the session that starts later.
    @MainActor
    @Test func lockedLaunchKeepsNetworkMonitor() async throws {
        let harness = try ScreensHarness(handler: Self.makeHandler())
        defer { harness.shutdown() }
        let account = Account(
            id: "account-1",
            address: harness.server.baseURL,
            userID: "us_1",
            username: "admin",
            displayName: "Admin",
            keyID: "ak_1",
            isAdmin: true,
            canAcquire: true,
            canDownload: true,
            pinnedKeySHA256: nil,
            serverVersion: .minimum
        )
        _ = try await harness.accountStore.save(account)
        try harness.secrets.setSecret("hs_key", for: account.id)
        let file = harness.supportDirectory.appendingPathComponent("accounts.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        let model = AppModel(dependencies: harness.dependencies)
        model.start()
        try await Task.sleep(for: .milliseconds(200))
        if case .launching = model.state {} else {
            Issue.record("expected launching while the account file cannot be read")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        model.sceneBecameActive()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        try await Task.sleep(for: .milliseconds(300))
        let before = harness.server.requests.count
        harness.networkContinuation.yield(NetworkPath(isSatisfied: true, isExpensive: false))
        await poll { harness.server.requests.count > before }
        #expect(harness.server.requests.count > before)
    }

    /// Checks an account file that cannot be read yet keeps the app launching until a scene opens.
    @MainActor
    @Test func unreadableAccountFileLeavesLaunching() async throws {
        let harness = try ScreensHarness(handler: Self.makeHandler())
        defer { harness.shutdown() }
        let file = harness.supportDirectory.appendingPathComponent("accounts.json")
        try Data("{}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        let model = AppModel(dependencies: harness.dependencies)
        model.start()
        try await Task.sleep(for: .milliseconds(200))
        if case .launching = model.state {
            // Still launching, as before the first unlock.
        } else {
            Issue.record("expected launching while the account file cannot be read")
        }

        // After the file can be read again, the next active scene loads it.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        model.sceneBecameActive()
        await poll {
            if case .signedOut = model.state { return true }
            return false
        }
    }

    /// Builds the shared stub handler for connect, sign-in and session start.
    private static func makeHandler() -> @Sendable (StubRequest) -> StubResponse {
        { request in
            switch request.path {
            case "/rest/getOpenSubsonicExtensions":
                return json("""
                {"subsonic-response":{"status":"ok","type":"hearthsound","serverVersion":"0.7.2"}}
                """)
            case "/api/v1/setup":
                return json(#"{"required":false}"#)
            case "/api/v1/auth/login":
                return StubResponse.data(
                    Data(loginSuccessJSON.utf8),
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "hs_session=sess123; Path=/; HttpOnly",
                    ]
                )
            case "/api/v1/me/api-keys":
                return json(createdKeyJSON, status: 201)
            case "/api/v1/auth/logout":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            case "/api/v1/auth/session":
                return json(sessionResponseJSON)
            case "/api/v1/system/info":
                return json(systemInfoJSON())
            case "/api/v1/events":
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([.init(Data(": keepalive\n\n".utf8), delay: .seconds(10))])
                )
            case "/api/v1/me/api-keys/ak_1":
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            default:
                return json("{}", status: 404)
            }
        }
    }

    /// Checks the whole onboarding flow from Connect through Sign In to a signed-in session.
    @MainActor
    @Test func connectSignInReachesSession() async throws {
        let harness = try ScreensHarness(handler: Self.makeHandler())
        defer { harness.shutdown() }
        let model = AppModel(dependencies: harness.dependencies)
        model.start()
        model.sceneBecameActive()
        await poll {
            if case .signedOut = model.state { return true }
            return false
        }
        guard case .signedOut(let connect) = model.state else {
            Issue.record("expected signedOut")
            return
        }
        #expect(connect.phase == .idle)

        connect.address = "http://127.0.0.1:\(harness.server.port)"
        connect.connect()
        await poll { connect.phase == .signingIn }
        let signIn = try #require(connect.signIn)
        #expect(signIn.address.port == Int(harness.server.port))
        #expect(signIn.serverVersion == .minimum)
        #expect(signIn.username == "")

        signIn.username = "admin"
        signIn.password = "secret-password"
        #expect(signIn.canSubmit)
        signIn.signIn()
        await poll {
            if case .signedIn = model.state { return true }
            return false
        }
        guard case .signedIn(let session) = model.state else {
            Issue.record("expected signedIn")
            return
        }
        #expect(session.account.username == "admin")
        #expect(session.account.keyID == "ak_1")
        #expect(session.account.serverVersion == .minimum)
        #expect(try harness.secrets.secret(for: session.account.id) == "hs_secret_value")

        let active = await harness.accountStore.active
        #expect(active?.id == session.account.id)
        #expect(active?.keyID == "ak_1")

        await poll {
            harness.server.requests.contains {
                $0.path == "/api/v1/auth/session" && $0.header("authorization") == "Bearer hs_secret_value"
            }
        }
        #expect(harness.server.requests.contains {
            $0.path == "/api/v1/auth/session" && $0.header("authorization") == "Bearer hs_secret_value"
        })

        await session.signOut()
        await poll {
            if case .signedOut = model.state { return true }
            return false
        }
        #expect(try harness.secrets.secret(for: session.account.id) == nil)
        _ = await harness.accountStore.load()
        let after = await harness.accountStore.active
        #expect(after == nil)
    }

    /// Checks a wrong password shows the wrong-password message.
    @MainActor
    @Test func wrongPasswordShowsError() async throws {
        let harness = try ScreensHarness { request in
            if request.path == "/api/v1/auth/login" {
                return json(
                    #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated"}"#,
                    status: 401,
                    headers: ["Content-Type": "application/problem+json"]
                )
            }
            return json("{}", status: 404)
        }
        defer { harness.shutdown() }
        let model = SignInModel(
            address: harness.server.baseURL,
            serverVersion: .minimum,
            clientName: "hearthsound-ios-test",
            http: harness.client,
            keyName: "Hearthsound on iPhone"
        )
        model.username = "admin"
        model.password = "wrong"
        model.signIn()
        await poll { model.error == .unauthorized }
        #expect(model.error == .unauthorized)
        #expect(!model.isSubmitting)
    }

    /// Checks a rate-limited sign-in carries the retry wait.
    @MainActor
    @Test func rateLimitCarriesWait() async throws {
        let harness = try ScreensHarness { request in
            if request.path == "/api/v1/auth/login" {
                return json(
                    #"{"type":"https://hearthsound.app/problems/rate-limited","title":"Rate limited","status":429,"code":"rate-limited"}"#,
                    status: 429,
                    headers: [
                        "Content-Type": "application/problem+json",
                        "Retry-After": "45",
                    ]
                )
            }
            return json("{}", status: 404)
        }
        defer { harness.shutdown() }
        let model = SignInModel(
            address: harness.server.baseURL,
            serverVersion: .minimum,
            clientName: "hearthsound-ios-test",
            http: harness.client,
            keyName: "Hearthsound on iPhone"
        )
        model.username = "admin"
        model.password = "pw"
        model.signIn()
        await poll { model.error == .rateLimited(after: 45) }
        #expect(model.error == .rateLimited(after: 45))
    }

    /// Checks a pasted API key is validated with session() and returns no key id.
    @MainActor
    @Test func apiKeySignIn() async throws {
        let harness = try ScreensHarness { request in
            if request.path == "/api/v1/auth/session" {
                if request.header("authorization") == "Bearer pasted_key" {
                    return json(sessionResponseJSON)
                }
                return json(
                    #"{"type":"https://hearthsound.app/problems/unauthenticated","title":"Unauthenticated","status":401,"code":"unauthenticated"}"#,
                    status: 401,
                    headers: ["Content-Type": "application/problem+json"]
                )
            }
            return json("{}", status: 404)
        }
        defer { harness.shutdown() }
        let model = SignInModel(
            address: harness.server.baseURL,
            serverVersion: .minimum,
            clientName: "hearthsound-ios-test",
            http: harness.client,
            keyName: "Hearthsound on iPhone"
        )
        let received = Locked<(String, String, String?)?>(nil)
        model.onSuccess = { user, key, keyID in
            received.set((user.id, key, keyID))
        }
        model.useAPIKey(true)
        model.apiKey = "pasted_key"
        model.signInWithAPIKey()
        await poll { received.get() != nil }
        let result = try #require(received.get())
        #expect(result.0 == "us_1")
        #expect(result.1 == "pasted_key")
        #expect(result.2 == nil)

        model.apiKey = "bad_key"
        model.signInWithAPIKey()
        await poll { model.error == .apiKeyRejected }
        #expect(model.error == .apiKeyRejected)
    }

    /// Builds a connect model for a harness whose question about local network access is open.
    @MainActor
    private func waitingConnect(_ harness: ScreensHarness) -> ConnectModel {
        harness.localNetworkAccess.set(nil)
        return ConnectModel(
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clientName: "hearthsound-ios-test",
            initialAddress: "http://127.0.0.1:\(harness.server.port)"
        )
    }

    /// Checks one tap on Connect shows only progress until local network access is allowed, then the sign-in form.
    @MainActor
    @Test func connectContinuesOnceLocalNetworkIsAllowed() async throws {
        let harness = try ScreensHarness(handler: Self.makeHandler())
        defer { harness.shutdown() }
        let connect = waitingConnect(harness)

        connect.connect()
        try await Task.sleep(for: .milliseconds(100))
        #expect(connect.phase == .probing)
        #expect(harness.server.requests.isEmpty)

        harness.localNetworkAccess.set(.allowed)
        await poll { connect.phase == .signingIn }
        #expect(connect.phase == .signingIn)
        #expect(connect.signIn?.address == harness.server.baseURL)
    }

    /// Checks denied local network access ends with its own message and lets the listener try again.
    @MainActor
    @Test func refusedLocalNetworkCanBeTriedAgain() async throws {
        let harness = try ScreensHarness(handler: Self.makeHandler())
        defer { harness.shutdown() }
        let connect = waitingConnect(harness)
        connect.connect()
        #expect(connect.phase == .probing)

        harness.localNetworkAccess.set(.denied)
        await poll { connect.phase != .probing }
        #expect(connect.phase == .failed(.localNetworkDenied))
        #expect(connect.signIn == nil)
        #expect(harness.server.requests.isEmpty)

        harness.localNetworkAccess.set(.allowed)
        connect.connect()
        await poll { connect.phase == .signingIn }
        #expect(connect.phase == .signingIn)
    }

    /// Checks editing the address stops an attempt that waits for access.
    @MainActor
    @Test func editingTheAddressStopsWaiting() async throws {
        let harness = try ScreensHarness(handler: Self.makeHandler())
        defer { harness.shutdown() }
        let connect = waitingConnect(harness)
        connect.connect()
        #expect(connect.phase == .probing)
        connect.address += "1"
        #expect(connect.phase == .idle)

        harness.localNetworkAccess.set(.allowed)
        try await Task.sleep(for: .milliseconds(200))
        #expect(connect.phase == .idle)
        #expect(harness.server.requests.isEmpty)
    }

    /// Checks the add-address sheet waits for local network access too, and then adds the address.
    @MainActor
    @Test func addAddressContinuesOnceLocalNetworkIsAllowed() async throws {
        let harness = try ScreensHarness(handler: Self.makeHandler())
        defer { harness.shutdown() }
        let port = Int(harness.server.port)
        let session = SessionModel(
            account: Account(
                id: "account-1",
                address: try #require(URL(string: "http://localhost:\(port)")),
                userID: "us_1",
                username: "admin",
                displayName: "Admin",
                keyID: "ak_1",
                isAdmin: true,
                canAcquire: true,
                canDownload: true,
                pinnedKeySHA256: nil,
                serverVersion: .minimum
            ),
            key: "hs_key",
            clientName: "hearthsound-ios-test",
            dependencies: harness.dependencies,
            http: harness.client,
            trustPolicy: harness.trustPolicy,
            accountStore: harness.accountStore,
            clock: harness.clock
        )
        let sheet = AddAddressModel(session: session)
        let added = Locked(false)
        sheet.onAdded = { added.set(true) }
        harness.localNetworkAccess.set(nil)
        sheet.address = harness.server.baseURL.absoluteString
        sheet.probe()
        try await Task.sleep(for: .milliseconds(100))
        #expect(sheet.phase == .probing)
        #expect(sheet.failure == nil)

        harness.localNetworkAccess.set(.allowed)
        await poll { added.get() }
        #expect(added.get())
        #expect(sheet.failure == nil)
    }

    /// Checks cancelling sign-in returns to the address form and keeps the address.
    @MainActor
    @Test func cancelSignInReturnsToAddress() async throws {
        let harness = try ScreensHarness(handler: Self.makeHandler())
        defer { harness.shutdown() }
        let model = AppModel(dependencies: harness.dependencies)
        model.start()
        await poll {
            if case .signedOut = model.state { return true }
            return false
        }
        guard case .signedOut(let connect) = model.state else {
            Issue.record("expected signedOut")
            return
        }
        connect.address = "http://127.0.0.1:\(harness.server.port)"
        connect.connect()
        await poll { connect.phase == .signingIn }
        let address = connect.address
        connect.cancelSignIn()
        #expect(connect.phase == .idle)
        #expect(connect.address == address)
        #expect(connect.signIn == nil)
    }

    /// Checks a failed key save discards the created key and leaves no account.
    @MainActor
    @Test func connectSignInKeySaveFailureRemovesAccount() async throws {
        let harness = try ScreensHarness(handler: Self.makeHandler())
        defer { harness.shutdown() }
        harness.secrets.failsOnSet = true
        let model = AppModel(dependencies: harness.dependencies)
        model.start()
        await poll {
            if case .signedOut = model.state { return true }
            return false
        }
        guard case .signedOut(let connect) = model.state else {
            Issue.record("expected signedOut")
            return
        }
        connect.address = "http://127.0.0.1:\(harness.server.port)"
        connect.connect()
        await poll { connect.phase == .signingIn }
        let signIn = try #require(connect.signIn)
        signIn.username = "admin"
        signIn.password = "secret-password"
        signIn.signIn()
        await poll {
            harness.server.requests.contains {
                $0.path == "/api/v1/me/api-keys/ak_1" && $0.method == "DELETE"
            }
        }
        await poll { connect.phase == .signingIn && signIn.error == .keyNotSaved }
        #expect(connect.phase == .signingIn)
        #expect(signIn.error == .keyNotSaved)
        let accounts = await harness.accountStore.accounts
        #expect(accounts.isEmpty)
        #expect(harness.server.requests.contains {
            $0.path == "/api/v1/me/api-keys/ak_1" && $0.method == "DELETE"
        })
    }
}

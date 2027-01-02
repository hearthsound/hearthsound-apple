// SPDX-License-Identifier: MPL-2.0
// AppModel: the app's top state, owning the stored accounts and the active session.
import Foundation
import HSModel
import HSNativeAPI
import HSStore
import HSTransport
import Observation

/// The app's top-level state.
///
/// It loads the stored account and key, seeds certificate pins, and switches
/// between onboarding, a signed-in session and the unreadable-account state.
@MainActor
@Observable
public final class AppModel {
    /// The top-level screen state.
    package enum State {
        /// Loading the stored account.
        case launching
        /// Signed out: connecting and signing in.
        case signedOut(ConnectModel)
        /// Signed in to a server.
        case signedIn(SessionModel)
        /// The stored key could not be read.
        case failed
    }

    /// The identifier of the background app refresh task.
    public static let refreshTaskIdentifier = "app.hearthsound.Hearthsound.refresh"

    /// The current state.
    package private(set) var state: State = .launching
    /// The saved accounts, oldest first, as stored.
    package private(set) var accounts: [Account] = []

    private let dependencies: AppDependencies
    private let accountStore: AccountStore
    private let trustPolicy: TrustPolicy
    private let http: HTTPClient
    private var clientName = "hearthsound-ios-00000000"
    private var started = false
    private var networkTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var lastAddress: String?
    private var latestNetworkPath: NetworkPath?
    private var wantsLoad = false
    private var isCarConnected = false
    private var isPhoneActive = false
    /// Whether a switch to another account is running.
    package var isSwitchingAccount: Bool { isSwitching }
    private var isSwitching = false

    /// Creates the app model.
    ///
    /// - Parameter dependencies: The runtime services injected by the app.
    public init(dependencies: AppDependencies) {
        self.dependencies = dependencies
        let trustPolicy = TrustPolicy()
        self.trustPolicy = trustPolicy
        self.http = HTTPClient(trustPolicy: trustPolicy, log: .live)
        self.accountStore = AccountStore(directory: dependencies.supportDirectory, log: .live)
    }

    /// Starts loading the stored account and monitors the network path.
    public func start() {
        guard !started else { return }
        started = true
        startNetworkMonitor()
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.load()
        }
    }

    /// Retries loading the stored account after the failed state.
    package func retry() {
        state = .launching
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.load()
        }
    }

    /// The phone scene became active.
    public func sceneBecameActive() {
        isPhoneActive = true
        if case .launching = state {
            if !started {
                start()
            } else {
                // A load is checking the account file; if it gives up, it loads again for this scene.
                wantsLoad = true
            }
            return
        }
        forwardActive()
    }

    /// The phone scene entered the background.
    public func sceneEnteredBackground() {
        isPhoneActive = false
        guard !isCarConnected else { return }
        forwardBackground()
    }

    /// A car connected and its screen became available.
    ///
    /// The car activates the session even when the phone stays locked.
    public func carConnected() {
        isCarConnected = true
        forwardActive()
    }

    /// A car disconnected.
    ///
    /// The session only enters the background when the phone is not active.
    public func carDisconnected() {
        isCarConnected = false
        guard !isPhoneActive else { return }
        forwardBackground()
    }

    /// Tells a signed-in session that a screen became active.
    private func forwardActive() {
        if case .signedIn(let session) = state {
            session.start()
            session.sceneBecameActive()
        }
    }

    /// Tells a signed-in session that every screen left the foreground, and submits the next
    /// background refresh when downloads have work a refresh can change.
    private func forwardBackground() {
        if case .signedIn(let session) = state {
            session.sceneEnteredBackground()
        }
        scheduleRefreshIfNeeded()
    }

    /// Handles a background app refresh: loads the account, refreshes downloads, hands over
    /// transfers and submits the next refresh.
    public func refreshDownloads() async {
        start()
        await loadTask?.value
        // Submit the next refresh before the network work, so a cancelled task cannot end the chain.
        scheduleRefreshIfNeeded()
        if case .signedIn(let session) = state {
            await session.refreshDownloads()
        }
        scheduleRefreshIfNeeded()
    }

    /// Submits the next background refresh when downloads have a source a refresh can re-read or
    /// a song being fetched.
    private func scheduleRefreshIfNeeded() {
        guard case .signedIn(let session) = state, session.downloads.needsBackgroundRefresh else { return }
        dependencies.scheduleRefresh()
    }

    /// Handles a background download session launch: loads the app and waits until its transfers settle.
    public func finishTransfers() async {
        start()
        await loadTask?.value
        if case .signedIn(let session) = state {
            await session.downloads.waitUntilDrained()
        }
    }

    /// Loads the stored accounts, the active key and the session.
    private func load() async {
        guard await accountStore.isReadable else {
            started = false
            if wantsLoad {
                wantsLoad = false
                start()
            }
            return
        }
        wantsLoad = false
        let stored = await accountStore.load()
        accounts = stored
        clientName = await accountStore.clientName
        for account in stored {
            for endpoint in account.addresses {
                if let pin = endpoint.pinnedKeySHA256 {
                    trustPolicy.setPin(pin, for: endpoint.address)
                }
            }
        }
        #if DEBUG
        await signInFromEnvironment()
        accounts = await accountStore.accounts
        #endif
        await eraseReplacedAccounts()
        guard let active = await accountStore.active else {
            state = .signedOut(makeConnectModel(initialAddress: nil, notice: nil))
            return
        }
        let key: String?
        do {
            key = try dependencies.secrets.secret(for: active.id)
        } catch {
            state = .failed
            return
        }
        guard let key else {
            state = .signedOut(
                makeConnectModel(initialAddress: active.address.absoluteString, notice: nil)
            )
            return
        }
        await open(active, key: key)
    }

    /// Closes any open session and opens a signed-in session for an account and its key.
    ///
    /// The account list is read again after the old session closed, so the session starts with the
    /// stored fields. Starts the session when the phone or the car is active and only the downloads
    /// otherwise. Runs as the load task, so background work waits for the new session.
    ///
    /// - Parameters:
    ///   - account: The account to open.
    ///   - key: The account's API key.
    private func open(_ account: Account, key: String) async {
        if case .signedIn(let session) = state {
            state = .launching
            await session.close()
        }
        await eraseReplacedAccounts()
        let stored = await accountStore.accounts
        accounts = stored
        let current = stored.first { $0.id == account.id } ?? account
        let session = makeSession(account: current, key: key)
        lastAddress = current.address.absoluteString
        state = .signedIn(session)
        if isPhoneActive || isCarConnected {
            session.start()
        } else {
            session.startDownloads()
            scheduleRefreshIfNeeded()
            Task { [weak self, weak session] in
                guard let session else { return }
                await session.downloads.waitUntilReconciled()
                guard let self, case .signedIn(let current) = self.state, current === session else { return }
                self.scheduleRefreshIfNeeded()
            }
        }
    }

    /// Deletes the key, library, downloads and caches of accounts that a newer sign-in replaced.
    ///
    /// Runs only while no session is open, so nothing still uses the files. What could not be deleted
    /// is tried again at the next launch or account change.
    private func eraseReplacedAccounts() async {
        let ids = await accountStore.replacedIDs
        guard !ids.isEmpty else { return }
        let roots = [dependencies.supportDirectory, dependencies.cachesDirectory]
        var erased: [String] = []
        for id in ids {
            guard (try? dependencies.secrets.removeSecret(for: id)) != nil,
                  await Self.removeAccountFolders(of: id, in: roots) else { continue }
            erased.append(id)
        }
        try? await accountStore.forgetReplaced(erased)
    }

    /// Removes an account's folders away from the main actor, because downloads can be many files.
    ///
    /// - Parameters:
    ///   - id: The account's id.
    ///   - roots: The directories that hold an `accounts` folder.
    /// - Returns: True when none of the folders is left.
    @concurrent
    private nonisolated static func removeAccountFolders(of id: String, in roots: [URL]) async -> Bool {
        // An empty id would name the folder of every account.
        guard !id.isEmpty else { return true }
        let folders = roots.map {
            $0.appendingPathComponent("accounts", isDirectory: true).appendingPathComponent(id, isDirectory: true)
        }
        for folder in folders {
            try? FileManager.default.removeItem(at: folder)
        }
        return !folders.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Switches to another saved account, closing the open session and opening the chosen one.
    ///
    /// Refuses while the open session is signing out or another switch runs, and answers true
    /// without doing anything for the account that is already open. An account that is no longer
    /// saved is refused and leaves the list. The key is read and the account made active first;
    /// when either fails the current session stays.
    ///
    /// - Parameter id: The account's id.
    /// - Returns: True when the switch started or the account was already open.
    package func switchAccount(to id: String) async -> Bool {
        guard !isSwitching else { return false }
        if case .signedIn(let session) = state {
            guard !session.isSigningOut else { return false }
            if session.account.id == id { return true }
        }
        isSwitching = true
        let saved = await accountStore.accounts
        guard let target = saved.first(where: { $0.id == id }) else {
            accounts = saved
            isSwitching = false
            return false
        }
        let key: String?
        do {
            key = try dependencies.secrets.secret(for: id)
        } catch {
            isSwitching = false
            return false
        }
        guard let key else {
            try? await accountStore.setActive(id: id)
            if case .signedIn(let session) = state {
                state = .launching
                await session.close()
            }
            let stored = await accountStore.accounts
            accounts = stored
            let address = (stored.first { $0.id == id } ?? target).address.absoluteString
            lastAddress = address
            state = .signedOut(makeConnectModel(initialAddress: address, notice: nil))
            isSwitching = false
            return true
        }
        do {
            try await accountStore.setActive(id: id)
        } catch {
            isSwitching = false
            return false
        }
        let previous = loadTask
        loadTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.open(target, key: key)
            self.isSwitching = false
        }
        return true
    }

    /// Builds the Connect screen for adding another account, with no saved accounts listed.
    ///
    /// - Returns: The connect model for the Add Account sheet.
    package func makeAddAccountModel() -> ConnectModel {
        makeConnectModel(initialAddress: nil, notice: nil, savedAccounts: [])
    }

    #if DEBUG
    /// Saves the account that `HS_SIGN_IN_URL` and `HS_SIGN_IN_KEY` name and makes it active, so a debug build opens signed in to a test server.
    ///
    /// Does nothing when either is missing. When the server refuses the key or does not answer, the app starts as usual.
    private func signInFromEnvironment() async {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["HS_SIGN_IN_URL"].flatMap(URL.init(string:)),
              let key = environment["HS_SIGN_IN_KEY"], !key.isEmpty
        else { return }
        let connection = ServerConnection(address: address, apiKey: key, clientName: clientName)
        do {
            let user = try await NativeAPI(connection: connection, http: http).session()
            let account = Account(
                id: UUID().uuidString.lowercased(),
                address: address,
                userID: user.id,
                username: user.username,
                displayName: user.displayName,
                keyID: nil,
                isAdmin: user.isAdmin,
                canAcquire: user.canAcquire,
                canDownload: user.canDownload,
                pinnedKeySHA256: nil,
                serverVersion: .minimum
            )
            let saved = try await accountStore.save(account)
            try dependencies.secrets.setSecret(key, for: saved.id)
        } catch {
            HSLog.live.error("Debug sign-in failed")
        }
    }
    #endif

    /// Builds a signed-in session and wires its sign-out transition.
    private func makeSession(account: Account, key: String) -> SessionModel {
        let session = SessionModel(
            account: account,
            key: key,
            clientName: clientName,
            dependencies: dependencies,
            http: http,
            trustPolicy: trustPolicy,
            accountStore: accountStore
        )
        if let path = latestNetworkPath {
            session.networkChanged(path)
        }
        session.onSignedOut = { [weak self, weak session] notice in
            guard let self, let session,
                  case .signedIn(let open) = self.state, open === session else { return }
            self.accounts.removeAll { $0.id == session.account.id }
            let address = self.lastAddress
            self.lastAddress = nil
            self.state = .signedOut(self.makeConnectModel(initialAddress: address, notice: notice))
        }
        return session
    }

    /// Builds the signed-out onboarding model and wires its sign-in and account-selection transitions.
    ///
    /// - Parameters:
    ///   - initialAddress: An address to prefill.
    ///   - notice: A notice shown above the address field.
    ///   - savedAccounts: The accounts the screen lists; defaults to the saved accounts.
    /// - Returns: The connect model.
    private func makeConnectModel(
        initialAddress: String?,
        notice: StatusMessage?,
        savedAccounts: [Account]? = nil
    ) -> ConnectModel {
        let model = ConnectModel(
            dependencies: dependencies,
            http: http,
            trustPolicy: trustPolicy,
            accountStore: accountStore,
            clientName: clientName,
            initialAddress: initialAddress,
            notice: notice,
            savedAccounts: savedAccounts ?? accounts
        )
        model.onSignedIn = { [weak self, weak model] account, key in
            model?.stop()
            guard let self else { return }
            self.handleSignedIn(account: account, key: key)
        }
        model.onSelectAccount = { [weak self] id in
            guard let self else { return false }
            return await self.switchAccount(to: id)
        }
        return model
    }

    /// Opens a newly signed-in account as the load task and revokes the key it replaces, when there was one.
    ///
    /// - Parameters:
    ///   - account: The account as stored after sign-in.
    ///   - key: Its new API key.
    private func handleSignedIn(account: Account, key: String) {
        let oldKeyID = replacedKeyID(for: account)
        let previous = loadTask
        loadTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.open(account, key: key)
            if let oldKeyID {
                Task { [weak self] in
                    await self?.revokeKey(oldKeyID, account: account, key: key)
                }
            }
        }
    }

    /// The key id this device stored for an account before a new sign-in, when it had another one.
    ///
    /// For the account that is open, the open session's key id is the old one.
    ///
    /// - Parameter account: The account as stored after sign-in, with the new key id.
    /// - Returns: The key id to revoke, or nil when there is none to revoke.
    private func replacedKeyID(for account: Account) -> String? {
        let stored: String?
        if case .signedIn(let session) = state, session.account.id == account.id {
            stored = session.account.keyID
        } else {
            stored = accounts.first { $0.id == account.id }?.keyID
        }
        guard let stored, !stored.isEmpty, stored != account.keyID else { return nil }
        return stored
    }

    /// Asks the server to revoke a key this device replaced, with the new key, ignoring failures.
    ///
    /// - Parameters:
    ///   - keyID: The key id to revoke.
    ///   - account: The account that holds the new key.
    ///   - key: The new API key.
    private func revokeKey(_ keyID: String, account: Account, key: String) async {
        let connection = ServerConnection(address: account.address, apiKey: key, clientName: clientName)
        _ = try? await NativeAPI(connection: connection, http: http).revokeCredential(.apiKey, id: keyID)
    }

    /// Watches the injected network change stream and forwards changes to the session.
    private func startNetworkMonitor() {
        guard networkTask == nil else { return }
        let changes = dependencies.networkChanges
        networkTask = Task { [weak self] in
            for await path in changes {
                guard let self else { return }
                self.latestNetworkPath = path
                if case .signedIn(let session) = self.state {
                    session.networkChanged(path)
                }
            }
        }
    }
}

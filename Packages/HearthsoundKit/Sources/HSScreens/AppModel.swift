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
        let accounts = await accountStore.load()
        clientName = await accountStore.clientName
        for account in accounts {
            for endpoint in account.addresses {
                if let pin = endpoint.pinnedKeySHA256 {
                    trustPolicy.setPin(pin, for: endpoint.address)
                }
            }
        }
        #if DEBUG
        await signInFromEnvironment()
        #endif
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
        let session = makeSession(account: active, key: key)
        lastAddress = active.address.absoluteString
        state = .signedIn(session)
        if isPhoneActive || isCarConnected {
            session.start()
        } else {
            session.startDownloads()
        }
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
                canUpload: user.canUpload,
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
        session.onSignedOut = { [weak self] notice in
            guard let self else { return }
            let address = self.lastAddress
            self.lastAddress = nil
            self.state = .signedOut(self.makeConnectModel(initialAddress: address, notice: notice))
        }
        return session
    }

    /// Builds the signed-out onboarding model and wires its sign-in transition.
    private func makeConnectModel(initialAddress: String?, notice: StatusMessage?) -> ConnectModel {
        let model = ConnectModel(
            dependencies: dependencies,
            http: http,
            trustPolicy: trustPolicy,
            accountStore: accountStore,
            clientName: clientName,
            initialAddress: initialAddress,
            notice: notice
        )
        model.onSignedIn = { [weak self] account, key in
            guard let self else { return }
            let session = self.makeSession(account: account, key: key)
            self.lastAddress = account.address.absoluteString
            self.state = .signedIn(session)
            if let path = self.latestNetworkPath {
                session.networkChanged(path)
            }
            session.start()
        }
        return model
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

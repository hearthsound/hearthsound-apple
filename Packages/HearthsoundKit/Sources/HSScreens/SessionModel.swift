// SPDX-License-Identifier: MPL-2.0
// SessionModel: the signed-in session, its models, events, re-authentication and sign-out.
import Foundation
import HSEvents
import HSModel
import HSNativeAPI
import HSPlayback
import HSRestAPI
import HSStore
import HSTransport
import Observation

/// A signed-in session: connection, models, events, re-authentication and sign-out.
@MainActor
@Observable
package final class SessionModel {
    /// The session's view of the server connection.
    package enum ConnectionStatus: Sendable, Equatable {
        /// The server is reachable.
        case online
        /// The device has no network connection.
        case offline
        /// The server did not answer.
        case unreachable
    }

    /// The signed-in account.
    package private(set) var account: Account
    /// The connection status line.
    package private(set) var connectionStatus: ConnectionStatus = .online
    /// The sign-in sheet shown after an unauthorized answer.
    package private(set) var reauthentication: SignInModel?
    /// Whether the app must stop with an update message for the native API version.
    package private(set) var requiresUpdate = false
    /// The server capabilities, when read.
    package private(set) var capabilities: ServerCapabilities?
    /// The playback controller.
    package let playback: PlaybackController
    /// The search model.
    package let search: SearchModel
    /// The artwork loader.
    package private(set) var artwork: ArtworkLoader
    /// Called after sign-out completes, with the revocation notice when one applies.
    package var onSignedOut: ((StatusMessage?) -> Void)?

    private let dependencies: AppDependencies
    private let http: HTTPClient
    private let trustPolicy: TrustPolicy
    private let accountStore: AccountStore
    private let clientName: String
    private let keyName: String
    private let clock: any HSTiming
    private let log: HSLog
    private var connection: ServerConnection
    private var native: NativeAPI
    private var rest: RestClient
    private var events: EventStream
    private var consumerTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var started = false

    /// Creates a session.
    ///
    /// - Parameters:
    ///   - account: The stored account.
    ///   - key: The account's API key.
    ///   - clientName: The Subsonic client name for this install.
    ///   - dependencies: The app's dependencies.
    ///   - http: The HTTP client.
    ///   - trustPolicy: The certificate policy.
    ///   - accountStore: The account store.
    ///   - clock: The timing clock for events, playback and deactivation.
    ///   - log: The package log.
    package init(
        account: Account,
        key: String,
        clientName: String,
        dependencies: AppDependencies,
        http: HTTPClient,
        trustPolicy: TrustPolicy,
        accountStore: AccountStore,
        clock: any HSTiming = SystemTiming(),
        log: HSLog = .live
    ) {
        self.account = account
        self.dependencies = dependencies
        self.http = http
        self.trustPolicy = trustPolicy
        self.accountStore = accountStore
        self.clientName = clientName
        self.keyName = dependencies.keyName
        self.clock = clock
        self.log = log

        let connection = ServerConnection(address: account.address, apiKey: key, clientName: clientName)
        self.connection = connection
        let native = NativeAPI(connection: connection, http: http)
        self.native = native
        let rest = RestClient(connection: connection, http: http)
        self.rest = rest
        let mediaDirectory = MediaDirectory(
            accountID: account.id,
            cachesDirectory: dependencies.cachesDirectory
        )
        try? mediaDirectory.prepare()
        let playback = PlaybackController(
            engine: dependencies.engine,
            session: dependencies.session,
            media: dependencies.media,
            rest: rest,
            canAcquire: account.canAcquire,
            mediaDirectory: mediaDirectory,
            http: http,
            clock: clock,
            log: log
        )
        self.playback = playback
        let artwork = ArtworkLoader(fetch: { id, size in
            try await native.image(id: id, size: size)
        })
        self.artwork = artwork
        let search = SearchModel(
            native: native,
            playback: playback,
            canAcquire: account.canAcquire,
            clock: clock,
            log: log
        )
        self.search = search
        self.events = EventStream(connection: connection, http: http, clock: clock, log: log)

        playback.artworkProvider = { [weak self] id, size in
            guard let self else { return nil }
            return await self.artwork.image(for: id, size: size)
        }
        playback.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
        search.onUnauthorized = { [weak self] in
            self?.openReauthentication()
        }
    }

    /// Starts the event stream and refreshes the account and server information.
    package func start() {
        guard !started else { return }
        started = true
        startEventConsumer()
        let events = self.events
        startTask = Task { [weak self] in
            guard let self else { return }
            await events.start()
            await self.refreshFromServer()
        }
    }

    /// The scene became active: start the events and reconnect at once.
    package func sceneBecameActive() {
        Task { [weak self] in
            guard let self else { return }
            await self.events.start()
            await self.events.wake()
        }
    }

    /// The network path changed: start the events and reconnect at once.
    package func networkChanged() {
        sceneBecameActive()
    }

    /// The scene entered the background: stop the events when not playing.
    package func sceneEnteredBackground() {
        let playing: Bool
        switch playback.phase {
        case .playing, .buffering, .recovering:
            playing = playback.isPlayRequested
        default:
            playing = false
        }
        if !playing {
            Task { [weak self] in
                await self?.events.stop()
            }
        }
    }

    /// Dismisses the re-authentication sheet.
    package func cancelReauthentication() {
        reauthentication = nil
    }

    /// Signs out: stops playback, revokes the key, and removes the key, account and media.
    ///
    /// Revoking the key is best effort; a failure does not block sign-out and
    /// reports the key that must be removed in the web client.
    package func signOut() async {
        playback.stop()
        startTask?.cancel()
        consumerTask?.cancel()
        await events.finishSignals()
        await events.stop()
        var notice: StatusMessage?
        if let keyID = account.keyID, !keyID.isEmpty {
            do {
                try await native.revokeKey(id: keyID)
            } catch {
                notice = .keyNotRevoked(keyName: keyName)
            }
        }
        try? dependencies.secrets.removeSecret(for: account.id)
        try? await accountStore.remove(id: account.id)
        let media = MediaDirectory(
            accountID: account.id,
            cachesDirectory: dependencies.cachesDirectory
        )
        media.remove()
        reauthentication = nil
        onSignedOut?(notice)
    }

    /// Starts consuming the event stream's signals.
    private func startEventConsumer() {
        consumerTask?.cancel()
        let stream = events
        consumerTask = Task { [weak self] in
            let signals = await stream.signals()
            for await signal in signals {
                guard let self else { return }
                await self.handle(signal)
            }
        }
    }

    /// Handles one event stream signal.
    private func handle(_ signal: EventSignal) async {
        switch signal {
        case .connected:
            connectionStatus = .online
        case .disconnected:
            do {
                try await rest.ping()
                connectionStatus = .online
            } catch let error as HSError {
                connectionStatus = error == .offline ? .offline : .unreachable
            } catch {
                connectionStatus = .unreachable
            }
        case .event(let event):
            playback.apply(event)
            search.apply(event)
        case .resync:
            playback.resync()
        case .unauthorized:
            openReauthentication()
        }
    }

    /// Reads the account and server information after launch.
    private func refreshFromServer() async {
        do {
            let user = try await native.session()
            await apply(user: user)
            let info = try await native.systemInfo()
            if info.version != account.serverVersion {
                let updated = account.withServerVersion(info.version)
                account = updated
                if let saved = try? await accountStore.save(updated) {
                    account = saved
                }
            }
            if info.apiVersion != 1 {
                requiresUpdate = true
                await events.stop()
                playback.stop()
                return
            }
            connectionStatus = .online
            capabilities = try? await rest.serverInfo()
        } catch let error as HSError {
            handleStartError(error)
        } catch {
            connectionStatus = .unreachable
        }
    }

    /// Applies refreshed permissions and profile fields from the session endpoint.
    private func apply(user: SignedInUser) async {
        let updated = account.applying(user: user)
        account = updated
        search.canAcquire = user.canAcquire
        playback.canAcquire = user.canAcquire
        if let saved = try? await accountStore.save(updated) {
            account = saved
        }
    }

    /// Maps a start-up error to the connection status or re-authentication.
    private func handleStartError(_ error: HSError) {
        switch error {
        case .unauthorized:
            openReauthentication()
        case .offline:
            connectionStatus = .offline
        default:
            connectionStatus = .unreachable
        }
    }

    /// Opens the re-authentication sheet with the server and username filled in.
    private func openReauthentication() {
        guard reauthentication == nil else { return }
        let model = SignInModel(
            address: account.address,
            serverVersion: account.serverVersion,
            clientName: clientName,
            http: http,
            keyName: keyName,
            initialUsername: account.username
        )
        model.onSuccess = { [weak self] user, key, keyID in
            guard let self else { return }
            Task { await self.completeReauthentication(user: user, key: key, keyID: keyID) }
        }
        reauthentication = model
    }

    /// Replaces the key and restarts the clients and event stream after re-authentication.
    private func completeReauthentication(
        user: SignedInUser,
        key: String,
        keyID: String?
    ) async {
        do {
            try dependencies.secrets.setSecret(key, for: account.id)
        } catch {
            return
        }
        let updated = account.applying(user: user).replacingKeyID(keyID)
        account = updated
        search.canAcquire = user.canAcquire
        playback.canAcquire = user.canAcquire
        if let saved = try? await accountStore.save(updated) {
            account = saved
        }
        reauthentication = nil

        let newConnection = ServerConnection(address: account.address, apiKey: key, clientName: clientName)
        connection = newConnection
        let newNative = NativeAPI(connection: newConnection, http: http)
        native = newNative
        rest = RestClient(connection: newConnection, http: http)
        playback.updateConnection(newConnection)
        search.update(native: newNative, canAcquire: user.canAcquire)
        artwork = ArtworkLoader(fetch: { id, size in
            try await newNative.image(id: id, size: size)
        })

        consumerTask?.cancel()
        await events.finishSignals()
        await events.stop()
        let newEvents = EventStream(connection: newConnection, http: http, clock: clock, log: log)
        events = newEvents
        startEventConsumer()
        await newEvents.start()
    }
}

private extension Account {
    /// Returns a copy with refreshed profile fields and permissions.
    func applying(user: SignedInUser) -> Account {
        Account(
            id: id,
            address: address,
            userID: user.id,
            username: user.username,
            displayName: user.displayName,
            keyID: keyID,
            isAdmin: user.isAdmin,
            canAcquire: user.canAcquire,
            canDownload: user.canDownload,
            canUpload: user.canUpload,
            pinnedKeySHA256: pinnedKeySHA256,
            serverVersion: serverVersion
        )
    }

    /// Returns a copy with a replaced key id, which may be nil for a pasted key.
    func replacingKeyID(_ newKeyID: String?) -> Account {
        Account(
            id: id,
            address: address,
            userID: userID,
            username: username,
            displayName: displayName,
            keyID: newKeyID,
            isAdmin: isAdmin,
            canAcquire: canAcquire,
            canDownload: canDownload,
            canUpload: canUpload,
            pinnedKeySHA256: pinnedKeySHA256,
            serverVersion: serverVersion
        )
    }

    /// Returns a copy with another server version.
    func withServerVersion(_ version: ServerVersion) -> Account {
        Account(
            id: id,
            address: address,
            userID: userID,
            username: username,
            displayName: displayName,
            keyID: keyID,
            isAdmin: isAdmin,
            canAcquire: canAcquire,
            canDownload: canDownload,
            canUpload: canUpload,
            pinnedKeySHA256: pinnedKeySHA256,
            serverVersion: version
        )
    }
}

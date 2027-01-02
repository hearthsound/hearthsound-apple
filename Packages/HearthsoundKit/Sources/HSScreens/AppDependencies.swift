// SPDX-License-Identifier: MPL-2.0
// AppDependencies: the runtime services the app injects into its models.
import Foundation
import HSModel
import HSPlayback
import HSStore
import HSTransport

/// The runtime services the app injects into its models.
public struct AppDependencies {
    /// The audio engine.
    public let engine: any AudioEngine
    /// The audio session controller.
    public let session: any AudioSessionControlling
    /// The Now Playing publisher.
    public let media: any SystemMediaPublishing
    /// The storage of account API keys.
    public let secrets: any SecretStore
    /// The directory holding `accounts.json` and other support files.
    public let supportDirectory: URL
    /// The caches directory holding fetched audio and images.
    public let cachesDirectory: URL
    /// The name given to this device's API keys.
    public let keyName: String
    /// Waits until the system reports whether a server's address can be reached.
    public let localNetworkAccess: @Sendable (URL) async -> LocalNetworkAccess
    /// Emits whenever the network path changes.
    public let networkChanges: AsyncStream<NetworkPath>
    /// Submits the next background app refresh. The app passes the system scheduler; tests leave it empty.
    public let scheduleRefresh: @MainActor () -> Void
    /// Creates the download transfers for one account and downloads folder.
    package var makeTransfers: @Sendable (_ accountID: String, _ directory: URL, _ trustPolicy: TrustPolicy) -> any DownloadTransferring = {
        accountID,
        directory,
        trustPolicy in
        BackgroundDownloads(
            identifier: "app.hearthsound.downloads.\(accountID)",
            directory: directory,
            trustPolicy: trustPolicy
        )
    }

    /// Creates the app's dependencies.
    ///
    /// - Parameters:
    ///   - engine: The audio engine.
    ///   - session: The audio session controller.
    ///   - media: The Now Playing publisher.
    ///   - secrets: The account key store.
    ///   - supportDirectory: The support directory holding `accounts.json`.
    ///   - cachesDirectory: The caches directory holding fetched files.
    ///   - keyName: The name given to this device's API keys.
    ///   - localNetworkAccess: Waits until the system reports whether a server's address can be reached.
    ///   - networkChanges: A stream that emits when the network path changes.
    ///   - scheduleRefresh: Submits the next background app refresh.
    public init(
        engine: any AudioEngine,
        session: any AudioSessionControlling,
        media: any SystemMediaPublishing,
        secrets: any SecretStore,
        supportDirectory: URL,
        cachesDirectory: URL,
        keyName: String,
        localNetworkAccess: @escaping @Sendable (URL) async -> LocalNetworkAccess,
        networkChanges: AsyncStream<NetworkPath>,
        scheduleRefresh: @escaping @MainActor () -> Void = {}
    ) {
        self.engine = engine
        self.session = session
        self.media = media
        self.secrets = secrets
        self.supportDirectory = supportDirectory
        self.cachesDirectory = cachesDirectory
        self.keyName = keyName
        self.localNetworkAccess = localNetworkAccess
        self.networkChanges = networkChanges
        self.scheduleRefresh = scheduleRefresh
    }
}

// SPDX-License-Identifier: MPL-2.0
// TestSupport: polling, locked state, JSON fixtures and the screens harness.
import Foundation
import HSEvents
import HSModel
import HSNativeAPI
import HSPlayback
import HSRestAPI
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// A thread-safe box for mutable test state.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    /// Creates a box with an initial value.
    init(_ value: Value) {
        self.value = value
    }

    /// Returns the current value.
    func get() -> Value {
        lock.withLock { value }
    }

    /// Replaces the value.
    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }

    /// Updates the value and returns the closure's result.
    @discardableResult
    func update<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.withLock { body(&value) }
    }
}

/// Polls a main-actor condition with a real-time timeout.
@MainActor
func poll(
    timeout: TimeInterval = 20,
    until condition: @escaping @MainActor () -> Bool
) async {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(timeout))
    while clock.now < deadline {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// Waits until the manual clock has a sleeper due after `delta` seconds.
@MainActor
func waitForDeadline(
    _ clock: ManualClock,
    after delta: TimeInterval,
    timeout: TimeInterval = 20
) async {
    await poll(timeout: timeout) {
        let now = clock.currentSeconds
        return clock.pendingDeadlineSeconds.contains { abs($0 - (now + delta)) < 0.005 }
    }
}

/// A JSON response.
func json(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> StubResponse {
    var all = headers
    if all["Content-Type"] == nil {
        all["Content-Type"] = "application/json"
    }
    return StubResponse.data(Data(text.utf8), status: status, headers: all)
}

/// A successful Subsonic envelope.
func restEnvelope(_ body: String) -> StubResponse {
    json("{\"subsonic-response\":{\"status\":\"ok\",\(body)}}")
}

/// A login success JSON body.
let loginSuccessJSON = """
{
  "csrfToken": "csrf123",
  "expiresAt": 1700000000000,
  "user": {
    "id": "us_1",
    "username": "admin",
    "displayName": "Admin",
    "isAdmin": true,
    "permissions": {"acquire": true, "download": true, "upload": false},
    "createdAt": 1,
    "updatedAt": 2
  }
}
"""

/// A created API key JSON body.
let createdKeyJSON = """
{
  "id": "ak_1",
  "name": "Hearthsound on iPhone",
  "prefix": "hs_abcd",
  "createdAt": 1700000000001,
  "secret": "hs_secret_value"
}
"""

/// A session response body.
let sessionResponseJSON = """
{
  "credential": "apiKey",
  "user": {
    "id": "us_1",
    "username": "admin",
    "displayName": "Admin",
    "isAdmin": true,
    "permissions": {"acquire": true, "download": true, "upload": false},
    "createdAt": 1,
    "updatedAt": 2
  }
}
"""

/// A system info JSON body.
func systemInfoJSON(apiVersion: Int = 1, version: String = "0.7.2") -> String {
    """
    {
      "apiVersion": \(apiVersion),
      "serverType": "hearthsound",
      "version": "\(version)",
      "features": {"acquireOnPlaylistAdd": false, "acquireOnSave": false, "serverBrowse": true, "uploads": false},
      "layers": [{"layer": "catalog", "instances": ["fixcat"]}]
    }
    """
}

/// A sample account pointed at a server.
@MainActor
func sampleAccount(
    id: String = "account-1",
    address: URL,
    keyID: String? = "ak_1",
    canAcquire: Bool = true,
    userID: String = "us_1",
    username: String = "admin"
) -> Account {
    Account(
        id: id,
        address: address,
        userID: userID,
        username: username,
        displayName: "Admin",
        keyID: keyID,
        isAdmin: true,
        canAcquire: canAcquire,
        canDownload: true,
        pinnedKeySHA256: nil,
        serverVersion: .minimum
    )
}

/// A running stub server with the app's fakes and directories.
@MainActor
final class ScreensHarness {
    let server: StubServer
    let client: HTTPClient
    let trustPolicy: TrustPolicy
    let engine: FakeEngine
    let session: FakeSession
    let media: FakeMediaPublisher
    let secrets: MemorySecretStore
    let clock: ManualClock
    let directory: URL
    let supportDirectory: URL
    let cachesDirectory: URL
    let accountStore: AccountStore
    let dependencies: AppDependencies
    let networkContinuation: AsyncStream<NetworkPath>.Continuation
    let transfers: FakeTransfers
    /// What the system reports about local network access; nil while its question is open.
    let localNetworkAccess: Locked<LocalNetworkAccess?>

    /// Creates a harness around a stub handler.
    init(handler: @escaping @Sendable (StubRequest) -> StubResponse) throws {
        let server = StubServer(handler: handler)
        let trustPolicy = TrustPolicy()
        let client = HTTPClient(trustPolicy: trustPolicy, log: HSLog { _, _ in })
        let engine = FakeEngine()
        let session = FakeSession()
        let media = FakeMediaPublisher()
        let secrets = MemorySecretStore()
        let clock = ManualClock()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-screens-tests-\(UUID().uuidString)", isDirectory: true)
        let supportDirectory = directory.appendingPathComponent("support", isDirectory: true)
        let cachesDirectory = directory.appendingPathComponent("caches", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cachesDirectory, withIntermediateDirectories: true)
        let accountStore = AccountStore(directory: supportDirectory, log: HSLog { _, _ in })
        let (networkStream, networkContinuation) = AsyncStream<NetworkPath>.makeStream()
        let transfers = FakeTransfers()
        let localNetworkAccess = Locked<LocalNetworkAccess?>(.allowed)
        var dependencies = AppDependencies(
            engine: engine,
            session: session,
            media: media,
            secrets: secrets,
            supportDirectory: supportDirectory,
            cachesDirectory: cachesDirectory,
            keyName: "Hearthsound on iPhone",
            localNetworkAccess: { _ in
                while !Task.isCancelled {
                    if let access = localNetworkAccess.get() { return access }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                return .unreachable
            },
            networkChanges: networkStream
        )
        dependencies.makeTransfers = { _, _, _ in transfers }

        self.server = server
        self.trustPolicy = trustPolicy
        self.client = client
        self.engine = engine
        self.session = session
        self.media = media
        self.secrets = secrets
        self.clock = clock
        self.directory = directory
        self.supportDirectory = supportDirectory
        self.cachesDirectory = cachesDirectory
        self.accountStore = accountStore
        self.dependencies = dependencies
        self.networkContinuation = networkContinuation
        self.transfers = transfers
        self.localNetworkAccess = localNetworkAccess
    }

    /// Stops the server, invalidates the client and finishes the network stream.
    func shutdown() {
        networkContinuation.finish()
        client.invalidate()
        server.stop()
    }
}

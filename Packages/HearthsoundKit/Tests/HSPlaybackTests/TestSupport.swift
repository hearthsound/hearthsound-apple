// SPDX-License-Identifier: MPL-2.0
// TestSupport: polling, locked state, JSON fixtures and the playback harness.
import Foundation
import HSNativeAPI
import HSModel
import HSPlayback
import HSRestAPI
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
    until condition: @MainActor () -> Bool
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

/// A successful Subsonic envelope around a body fragment.
func envelope(_ body: String) -> StubResponse {
    StubResponse.data(
        Data("{\"subsonic-response\":{\"status\":\"ok\",\(body)}}".utf8),
        status: 200,
        headers: ["Content-Type": "application/json"]
    )
}

/// A `getSong` answer with a stored file, or without one when the content type is empty.
func songResponse(
    id: String, contentType: String, suffix: String, duration: Int = 180, channels: Int? = nil
) -> StubResponse {
    if contentType.isEmpty {
        return envelope(
            "\"song\":{\"id\":\"\(id)\",\"title\":\"Song\",\"contentType\":\"\",\"suffix\":\"\",\"size\":0,\"duration\":0,\"hearthsound\":{\"availability\":\"remote\",\"inLibrary\":false}}"
        )
    }
    let channelCount = channels.map { "\"channelCount\":\($0)," } ?? ""
    return envelope(
        "\"song\":{\"id\":\"\(id)\",\"title\":\"Song\",\"contentType\":\"\(contentType)\",\"suffix\":\"\(suffix)\",\(channelCount)\"size\":12345,\"duration\":\(duration),\"hearthsound\":{\"availability\":\"local\",\"inLibrary\":true,\"quality\":{\"format\":\"\(suffix)\",\"bitrateKbps\":900,\"sampleRate\":44100,\"bitDepth\":16,\"lossless\":true}}}"
    )
}

/// An `hsAcquire` answer with the given row objects.
func acquireResponse(_ rows: [String]) -> StubResponse {
    envelope("\"acquisitions\":{\"acquisition\":[\(rows.joined(separator: ","))]}")
}

/// An `hsGetAvailability` answer with the given entry objects.
func availabilityResponse(_ entries: [String]) -> StubResponse {
    envelope("\"availabilities\":{\"availability\":[\(entries.joined(separator: ","))]}")
}

/// Some stream bytes for sources the fake engine never decodes.
func audioResponse() -> StubResponse {
    StubResponse.data(
        Data((0..<8192).map { UInt8(truncatingIfNeeded: $0) }),
        status: 200,
        headers: ["Content-Type": "audio/flac"]
    )
}

/// The `id` form field of a REST request.
func requestID(_ request: StubRequest) -> String? {
    request.formValues.first { $0.name == "id" }?.value
}

/// A running playback controller with fakes and a stub server.
@MainActor
final class PlaybackHarness {
    let server: StubServer
    let client: HTTPClient
    let engine: FakeEngine
    let session: FakeSession
    let media: FakeMediaPublisher
    let clock: ManualClock
    let controller: PlaybackController
    let library: LibraryStore
    let songFiles: SongFiles
    let directory: URL

    /// Creates a harness around a stub handler.
    ///
    /// - Parameters:
    ///   - account: The account to use, when the test needs another one.
    ///   - handler: The stub server handler.
    ///   - shuffle: Shuffles queue indices; defaults to a real shuffle.
    init(
        account: Account? = nil,
        shuffle: @escaping @Sendable ([Int]) -> [Int] = { $0.shuffled() },
        handler: @escaping @Sendable (StubRequest) -> StubResponse
    ) throws {
        let server = StubServer(handler: handler)
        let client = HTTPClient(log: HSLog { _, _ in })
        let engine = FakeEngine()
        let session = FakeSession()
        let media = FakeMediaPublisher()
        let clock = ManualClock()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-playback-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        self.server = server
        self.client = client
        self.engine = engine
        self.session = session
        self.media = media
        self.clock = clock
        self.directory = directory

        let address = server.baseURL
        let resolvedAccount = account ?? Account(
            id: "account-1",
            address: address,
            userID: "us_1",
            username: "admin",
            displayName: "Admin",
            keyID: "ak_1",
            isAdmin: true,
            canAcquire: true,
            canDownload: true,
            canUpload: false,
            pinnedKeySHA256: nil,
            serverVersion: .minimum
        )
        let connection = ServerConnection(address: address, apiKey: "k", clientName: "c")
        let rest = RestClient(connection: connection, http: client)
        let native = NativeAPI(connection: connection, http: client)
        let mediaDirectory = MediaDirectory(accountID: resolvedAccount.id, cachesDirectory: directory)
        try mediaDirectory.prepare()
        let library = LibraryStore(
            accountID: resolvedAccount.id,
            supportDirectory: directory,
            log: HSLog { _, _ in }
        )
        self.library = library
        let songFiles = SongFiles(accountID: resolvedAccount.id, cachesDirectory: directory, supportDirectory: directory, library: library)
        self.songFiles = songFiles
        self.controller = PlaybackController(
            engine: engine,
            session: session,
            media: media,
            rest: rest,
            native: native,
            canAcquire: resolvedAccount.canAcquire,
            mediaDirectory: mediaDirectory,
            library: library,
            songFiles: songFiles,
            http: client,
            clock: clock,
            shuffle: shuffle
        )
    }

    /// Stops the server and client.
    func shutdown() {
        client.invalidate()
        server.stop()
    }
}

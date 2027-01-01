// SPDX-License-Identifier: MPL-2.0
// DownloadManagerTests: the download state machine against a stub server and fake transfers.
import Foundation
import HSModel
import HSPlayback
import HSRestAPI
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// A song for the download tests.
private func song(_ id: String, title: String? = nil) -> Song {
    Song(
        id: id,
        title: title ?? id,
        artists: [ArtistCredit(id: "ar_1", name: "Artist")],
        albumID: "al_1",
        albumTitle: "Album",
        duration: 180,
        availability: .local,
        inLibrary: true,
        isExplicit: false,
        hasImage: true
    )
}

/// A `getSong` answer with a stored file of the given size.
private func songAnswer(
    id: String,
    size: Int64 = 400,
    contentType: String = "audio/flac",
    suffix: String = "flac"
) -> StubResponse {
    StubResponse.data(
        Data("""
            {"subsonic-response":{"status":"ok","song":{"id":"\(id)","title":"Song",\
            "contentType":"\(contentType)","suffix":"\(suffix)","size":\(size),"duration":180,\
            "hearthsound":{"availability":"local","inLibrary":true}}}}
            """.utf8),
        status: 200,
        headers: ["Content-Type": "application/json"]
    )
}


/// An acquisition row for the fetch tests.
private func acquisition(
    id: String,
    target: String,
    state: AcquisitionState,
    percent: Int? = nil,
    reason: FailureReason? = nil
) -> Acquisition {
    Acquisition(
        id: id,
        targetID: target,
        state: state,
        percent: percent,
        awaitingSource: false,
        parkReason: nil,
        fastStart: false,
        progressive: false,
        failureReason: reason,
        failureDetail: nil
    )
}

/// A stub handler answering `getSong` with the given size provider.
private func songStub(size: @escaping @Sendable () -> Int64 = { 400 }) -> @Sendable (StubRequest) -> StubResponse {
    { request in
        if request.path == "/rest/getSong" {
            let id = requestID(request) ?? ""
            if id.hasPrefix("tr_cloud") {
                return StubResponse.data(
                    Data("""
                        {"subsonic-response":{"status":"ok","song":{"id":"\(id)","title":"Cloud",\
                        "contentType":"","suffix":"","size":0,"duration":0,\
                        "hearthsound":{"availability":"remote","inLibrary":true}}}}
                        """.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return songAnswer(id: id, size: size())
        }
        return StubResponse.data(Data(), status: 404)
    }
}

/// A download manager with a real store, folder and stub server, and fake transfers.
@MainActor
private final class DownloadHarness {
    let server: StubServer
    let client: HTTPClient
    let library: LibraryStore
    let files: SongFiles
    let transfers: FakeTransfers
    let clock: ManualClock
    let directory: URL
    let rest: RestClient
    var manager: DownloadManager!
    /// Whether the account may ask the server to fetch songs.
    var canAcquire: Bool

    /// Creates the harness around a stub handler.
    ///
    /// - Parameters:
    ///   - autoStart: Whether to create and start the manager at once; false lets the test prepare state first.
    ///   - canAcquire: Whether the account may ask the server to fetch songs.
    ///   - handler: The stub server handler.
    init(
        autoStart: Bool = true,
        canAcquire: Bool = true,
        handler: @escaping @Sendable (StubRequest) -> StubResponse
    ) throws {
        self.canAcquire = canAcquire
        server = StubServer(handler: handler)
        client = HTTPClient(log: HSLog { _, _ in })
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-download-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        library = LibraryStore(accountID: "acct", supportDirectory: directory, log: HSLog { _, _ in })
        files = SongFiles(accountID: "acct", cachesDirectory: directory, supportDirectory: directory, library: library)
        transfers = FakeTransfers()
        clock = ManualClock()
        rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        if autoStart {
            manager = makeManager()
        }
    }

    /// Creates the manager when the harness was made without one.
    @discardableResult
    func start() -> DownloadManager {
        if manager == nil {
            manager = makeManager()
        }
        return manager
    }

    /// Creates a manager on the same store, files and transfers.
    func makeManager(
        availableBytes: @escaping @Sendable () -> Int64 = { Int64.max }
    ) -> DownloadManager {
        DownloadManager(
            library: library,
            files: files,
            transfers: transfers,
            rest: rest,
            clock: ManualClockTiming(clock),
            canDownload: true,
            canAcquire: canAcquire,
            availableBytes: availableBytes
        )
    }

    /// Writes a file into the downloads folder.
    @discardableResult
    func writeFile(_ name: String, bytes: Int) throws -> URL {
        try FileManager.default.createDirectory(at: files.downloadsDirectory, withIntermediateDirectories: true)
        let url = files.downloadsDirectory.appendingPathComponent(name)
        try Data(count: bytes).write(to: url)
        return url
    }

    /// Waits for a transfer to start and returns its request and job.
    func started(_ count: Int = 1) async throws -> (URLRequest, TransferJob) {
        await poll { self.transfers.starts.count >= count }
        return try #require(transfers.starts.count >= count ? transfers.starts[count - 1] : nil)
    }

    /// Simulates a successful transfer: writes the file and emits the finished event.
    func complete(_ job: TransferJob, bytes: Int) async throws {
        try writeFile(job.fileName, bytes: bytes)
        transfers.running.removeAll { $0.songID == job.songID }
        transfers.emit(.finished(job, status: 200, byteCount: Int64(bytes)))
    }

    /// Simulates a transfer outcome without writing a file.
    func emitFinished(_ job: TransferJob, status: Int, byteCount: Int64 = 0) {
        transfers.running.removeAll { $0.songID == job.songID }
        transfers.emit(.finished(job, status: status, byteCount: byteCount))
    }

    /// Simulates a failed transfer.
    func fail(_ job: TransferJob, _ error: HSError) {
        transfers.running.removeAll { $0.songID == job.songID }
        transfers.emit(.failed(job, error))
    }

    /// Stops everything and removes the folders.
    func shutdown() async {
        await manager.stop()
        server.stop()
        client.invalidate()
        library.erase()
        try? FileManager.default.removeItem(at: directory)
    }
}

/// A timing clock backed by a manual clock.
private struct ManualClockTiming: HSTiming {
    let clock: ManualClock

    /// Creates the timing around a manual clock.
    init(_ clock: ManualClock) {
        self.clock = clock
    }

    /// Monotonic time in seconds.
    var currentSeconds: TimeInterval {
        clock.currentSeconds
    }

    /// Sleeps until the manual clock advances.
    func sleep(for duration: TimeInterval) async throws {
        try await clock.sleep(for: .seconds(duration))
    }
}

@Suite("Download manager")
@MainActor
struct DownloadManagerTests {
    /// A wanted song starts one transfer with the right request, file name and size, and finishing it marks it done.
    @Test func startsAndFinishes() async throws {
        let harness = try DownloadHarness(handler: songStub())
        defer { Task { await harness.shutdown() } }
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (request, job) = try await harness.started()
        #expect(request.url?.path == "/rest/download")
        #expect(request.url?.query?.contains("id=tr_1") == true)
        #expect(job.fileName == "tr_1-400.flac")
        #expect(job.expectedBytes == 400)
        #expect(harness.manager.items["tr_1"]?.state == .downloading(fraction: nil))
        #expect(harness.manager.holders(of: "tr_1") == [.liked])

        try await harness.complete(job, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }
        #expect(harness.manager.done.contains("tr_1"))
        #expect(harness.manager.items["tr_1"] == nil)
        #expect(FileManager.default.fileExists(atPath: harness.files.downloadsDirectory.appendingPathComponent("tr_1-400.flac").path))
        let row = try #require(harness.library.keptSong(songID: "tr_1"))
        #expect(row.isDownload)
        #expect(row.byteCount == 400)
        #expect(harness.manager.summary(of: .liked).isComplete)
        #expect(harness.transfers.starts.count == 1)
        await harness.shutdown()
    }

    /// A finished download that is still wanted is left alone on the next pass.
    @Test func finishedDownloadIsLeftAlone() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (_, job) = try await harness.started()
        try await harness.complete(job, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }
        await harness.manager.waitUntilReconciled()
        await harness.manager.waitUntilReconciled()
        #expect(harness.transfers.starts.count == 1)
        #expect(harness.manager.done.contains("tr_1"))
        await harness.shutdown()
    }

    /// A download row whose file vanished is removed and downloaded again.
    @Test func missingFileRestartsDownload() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (_, job) = try await harness.started()
        try await harness.complete(job, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }
        try FileManager.default.removeItem(
            at: harness.files.downloadsDirectory.appendingPathComponent(job.fileName)
        )
        await harness.manager.waitUntilReconciled()
        let (_, second) = try await harness.started(2)
        #expect(second.songID == "tr_1")
        #expect(await harness.files.kept(songID: "tr_1") == nil)
        await harness.shutdown()
    }

    /// A running transfer is followed without starting another.
    @Test func runningTransferIsFollowed() async throws {
        let harness = try DownloadHarness(autoStart: false, handler: songStub())
        try await harness.library.saveDownloadSource(key: "liked", songs: [song("tr_1")])
        let job = TransferJob(songID: "tr_1", fileName: "tr_1-400.flac", expectedBytes: 400, revision: 0)
        harness.transfers.running = [job]
        harness.start()
        await harness.manager.waitUntilReconciled()
        #expect(harness.manager.items["tr_1"]?.state == .downloading(fraction: nil))
        #expect(harness.transfers.starts.isEmpty)
        harness.transfers.emit(.progress(job, received: 200, expected: 400))
        await poll { harness.manager.items["tr_1"]?.state == .downloading(fraction: 0.5) }
        #expect(harness.manager.items["tr_1"]?.state == .downloading(fraction: 0.5))
        await harness.shutdown()
    }

    /// An attempt whose file already arrived is finished without a transfer.
    @Test func attemptWithFileFinishes() async throws {
        let harness = try DownloadHarness(autoStart: false, handler: songStub())
        try await harness.library.saveDownloadSource(key: "liked", songs: [song("tr_1")])
        try harness.writeFile("tr_1-400.flac", bytes: 400)
        try await harness.library.saveAttempt(DownloadAttempt(
            songID: "tr_1",
            fileName: "tr_1-400.flac",
            file: StoredFile(contentType: "audio/flac", suffix: "flac", size: 400, duration: 180),
            isTranscode: false
        ))
        harness.start()
        await harness.manager.waitUntilReconciled()
        await poll { harness.manager.done.contains("tr_1") }
        #expect(harness.transfers.starts.isEmpty)
        #expect(harness.manager.done.contains("tr_1"))
        await harness.shutdown()
    }

    /// A kept copy of the same file and size becomes the download without a transfer.
    @Test func adoptsKeptCopy() async throws {
        let harness = try DownloadHarness(handler: songStub())
        try FileManager.default.createDirectory(at: harness.files.directory, withIntermediateDirectories: true)
        let keptURL = harness.files.directory.appendingPathComponent("kept.flac")
        try Data(count: 400).write(to: keptURL)
        let stored = StoredFile(contentType: "audio/flac", suffix: "flac", size: 400, duration: 180)
        await harness.files.keep(linkedFile: keptURL, songID: "tr_1", file: stored)
        harness.manager.add(.liked, songs: [song("tr_1")])
        await poll { harness.manager.done.contains("tr_1") }
        #expect(harness.manager.done.contains("tr_1"))
        #expect(harness.transfers.starts.isEmpty)
        let row = try #require(harness.library.keptSong(songID: "tr_1"))
        #expect(row.isDownload)
        #expect(row.fileName == "tr_1-400.flac")
        await harness.shutdown()
    }

    /// A song the server does not have fails as not on the server when the account may not fetch it.
    @Test func missingSongFailsNotOnServer() async throws {
        let harness = try DownloadHarness(canAcquire: false, handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_cloud")])
        await poll {
            if case .failed(.notOnServer) = harness.manager.items["tr_cloud"]?.state { return true }
            return false
        }
        #expect(harness.manager.items["tr_cloud"]?.state == .failed(.notOnServer))
        #expect(harness.transfers.starts.isEmpty)
        #expect(!harness.server.requests.contains { $0.path.hasSuffix("/hsAcquire") })
        await harness.shutdown()
    }

    /// A 404 transfer marks the song not on the server and keeps the reason.
    @Test func transfer404MarksNotOnServer() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (_, job) = try await harness.started()
        harness.emitFinished(job, status: 404)
        await poll {
            if case .failed(.notOnServer) = harness.manager.items["tr_1"]?.state { return true }
            return false
        }
        #expect(harness.manager.items["tr_1"]?.state == .failed(.notOnServer))
        let attempt = try #require(try harness.library.attempt(songID: "tr_1"))
        #expect(attempt.failure == .notOnServer)
        // A later reconcile keeps the failure instead of retrying.
        await harness.manager.waitUntilReconciled()
        #expect(harness.transfers.starts.count == 1)
        #expect(harness.manager.items["tr_1"]?.state == .failed(.notOnServer))
        await harness.shutdown()
    }

    /// Failures count up to three attempts, then show a server error until retried.
    @Test func threeAttemptsThenFailedUntilRetry() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (_, first) = try await harness.started()
        harness.fail(first, .decoding)
        await poll { harness.manager.items["tr_1"]?.state == .waiting(.server) }
        #expect((try harness.library.attempt(songID: "tr_1"))?.attempts == 1)

        // A normal reconcile waits for the connection.
        await harness.manager.waitUntilReconciled()
        #expect(harness.transfers.starts.count == 1)

        harness.manager.connected()
        let (_, second) = try await harness.started(2)
        harness.fail(second, .decoding)
        await poll { ((try? harness.library.attempt(songID: "tr_1")) ?? nil)?.attempts == 2 }

        harness.manager.connected()
        let (_, third) = try await harness.started(3)
        harness.fail(third, .decoding)
        await poll { harness.manager.items["tr_1"]?.state == .failed(.serverError) }
        #expect((try harness.library.attempt(songID: "tr_1"))?.failure == .serverError)
        #expect(harness.manager.summary(of: .liked).failed == 1)

        await harness.manager.waitUntilReconciled()
        #expect(harness.transfers.starts.count == 3)

        harness.manager.retry(.liked)
        let (_, fourth) = try await harness.started(4)
        #expect(fourth.songID == "tr_1")
        await harness.shutdown()
    }

    /// A cancelled transfer counts no attempt and starts again, without waiting for a connection.
    @Test func cancelledIsNotCounted() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (_, job) = try await harness.started()
        harness.fail(job, .cancelled)
        let (_, second) = try await harness.started(2)
        #expect(second.songID == "tr_1")
        #expect((try harness.library.attempt(songID: "tr_1"))?.attempts == 0)
        await harness.shutdown()
    }

    /// A lookup that fails with a server error waits instead of leaving no mark.
    @Test func lookupServerErrorWaits() async throws {
        let serverError = Locked(true)
        let harness = try DownloadHarness(handler: { request in
            if request.path == "/rest/getSong", serverError.get() {
                return StubResponse.data(Data("{\"error\":\"oops\"}".utf8), status: 503)
            }
            return songStub()(request)
        })
        harness.manager.add(.liked, songs: [song("tr_1")])
        await poll { harness.manager.items["tr_1"]?.state == .waiting(.server) }
        #expect(harness.manager.items["tr_1"]?.state == .waiting(.server))
        #expect(harness.transfers.starts.isEmpty)

        serverError.set(false)
        harness.manager.connected()
        let (_, job) = try await harness.started()
        #expect(job.songID == "tr_1")
        await harness.shutdown()
    }

    /// A song the server reports as deleted (error 70) fails as not on the server when it may not be fetched.
    @Test func lookupNotFoundIsMissing() async throws {
        let harness = try DownloadHarness(canAcquire: false, handler: { request in
            if request.path == "/rest/getSong" {
                return StubResponse.data(
                    Data("""
                        {"subsonic-response":{"status":"failed","error":{"code":70,"message":"Song not found"}}}
                        """.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return StubResponse.data(Data(), status: 404)
        })
        harness.manager.add(.liked, songs: [song("tr_gone")])
        await poll {
            if case .failed(.notOnServer) = harness.manager.items["tr_gone"]?.state { return true }
            return false
        }
        #expect(harness.manager.items["tr_gone"]?.state == .failed(.notOnServer))
        #expect(harness.transfers.starts.isEmpty)
        await harness.shutdown()
    }

    /// Signing out during a lookup starts nothing and stores nothing once the lookup answers.
    @Test func signOutDuringLookupStartsNothing() async throws {
        let gate = DispatchSemaphore(value: 0)
        let harness = try DownloadHarness(handler: { request in
            if request.path == "/rest/getSong" {
                gate.wait()
                return songStub()(request)
            }
            return StubResponse.data(Data(), status: 404)
        })
        harness.manager.add(.liked, songs: [song("tr_1")])
        await poll { harness.server.requests.contains { $0.path == "/rest/getSong" } }
        await harness.manager.stop()
        gate.signal()
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.transfers.starts.isEmpty)
        #expect(try harness.library.attempts().isEmpty)
        await harness.shutdown()
    }

    /// A refused key in the source list ends the pass: no lookup per song goes out afterwards.
    @Test func refusedKeyEndsTheLookupPass() async throws {
        let harness = try DownloadHarness(canAcquire: false, handler: { request in
            if request.path == "/rest/getStarred2" {
                return StubResponse.data(
                    Data("""
                        {"subsonic-response":{"status":"failed","error":{"code":40,"message":"Wrong username or password"}}}
                        """.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            if request.path == "/rest/getSong" {
                return songAnswer(id: requestID(request) ?? "")
            }
            return StubResponse.data(Data(), status: 404)
        })
        harness.manager.add(.liked, songs: [song("tr_1"), song("tr_2")])
        await poll { harness.server.requests.contains { $0.path == "/rest/getStarred2" } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.server.requests.map(\.path) == ["/rest/getStarred2"])
        #expect(harness.transfers.starts.isEmpty)
        await harness.shutdown()
    }

    /// Pausing during a source lookup starts no lookup per song and no transfer.
    @Test func pauseDuringSourceLookupStartsNothing() async throws {
        let gate = DispatchSemaphore(value: 0)
        let harness = try DownloadHarness(handler: { request in
            if request.path == "/rest/getStarred2" {
                gate.wait()
                return StubResponse.data(
                    Data("""
                        {"subsonic-response":{"status":"ok","starred2":{"song":[]}}}
                        """.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            if request.path == "/rest/getSong" {
                return songAnswer(id: requestID(request) ?? "")
            }
            return StubResponse.data(Data(), status: 404)
        })
        harness.manager.add(.liked, songs: [song("tr_1"), song("tr_2")])
        await poll { harness.server.requests.contains { $0.path == "/rest/getStarred2" } }
        await harness.manager.pause()
        gate.signal()
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.server.requests.map(\.path) == ["/rest/getStarred2"])
        #expect(harness.transfers.starts.isEmpty)
        await harness.shutdown()
    }

    /// A network path that blocks cellular stops a running transfer and resumes it when the path allows.
    @Test func networkBlocksRunningTransfer() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (_, job) = try await harness.started()
        harness.manager.networkChanged(NetworkPath(isSatisfied: true, isExpensive: true))
        await poll { harness.manager.items["tr_1"]?.state == .waiting(.wifi) }
        #expect(harness.transfers.cancels.contains(["tr_1"]))
        #expect(harness.manager.items["tr_1"]?.state == .waiting(.wifi))

        harness.manager.networkChanged(NetworkPath(isSatisfied: true, isExpensive: false))
        let (_, resumed) = try await harness.started(2)
        #expect(resumed.songID == job.songID)
        await harness.shutdown()
    }

    /// Retry restarts only the failed songs of a list and leaves a running one alone.
    @Test func retryTouchesOnlyFailedSongs() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1"), song("tr_2")])
        await poll { harness.transfers.starts.count == 2 }
        let first = try #require(harness.transfers.starts.first { $0.1.songID == "tr_1" }?.1)
        harness.emitFinished(first, status: 404)
        await poll {
            if case .failed(.notOnServer) = harness.manager.items["tr_1"]?.state { return true }
            return false
        }
        harness.manager.retry(.liked)
        let (_, restarted) = try await harness.started(3)
        #expect(restarted.songID == "tr_1")
        #expect(harness.transfers.cancels.isEmpty)
        await harness.shutdown()
    }

    /// A server error during recovery keeps the files for the next connect; only a deleted song removes one.
    @Test func recoveryKeepsFilesOnServerError() async throws {
        let failing = Locked(true)
        let server = StubServer(handler: { request in
            if request.path == "/rest/getSong", failing.get() {
                return StubResponse.data(Data("{}".utf8), status: 503)
            }
            return songStub()(request)
        })
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-download-recover-err-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(accountID: "acct", supportDirectory: directory, log: HSLog { _, _ in })
        defer { library.erase() }
        let files = SongFiles(accountID: "acct", cachesDirectory: directory, supportDirectory: directory, library: library)
        try FileManager.default.createDirectory(at: files.downloadsDirectory, withIntermediateDirectories: true)
        let file = files.downloadsDirectory.appendingPathComponent("tr_1-400.flac")
        try Data(count: 400).write(to: file)
        let transfers = FakeTransfers()
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        await library.setSetting(true, key: DownloadManager.recoveryKey)
        let manager = DownloadManager(
            library: library,
            files: files,
            transfers: transfers,
            rest: rest,
            clock: ManualClockTiming(ManualClock()),
            canDownload: true,
            canAcquire: true
        )
        manager.connected()
        await poll { server.requests.contains { $0.path == "/rest/getSong" } }
        try await Task.sleep(for: .milliseconds(150))
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(!manager.done.contains("tr_1"))

        failing.set(false)
        manager.connected()
        await poll { manager.done.contains("tr_1") }
        #expect(manager.done.contains("tr_1"))
        #expect(manager.sources[.songs] == ["tr_1"])
        await manager.stop()
    }

    /// A 401 asks for re-authentication for the current revision; an old revision restarts instead.
    @Test func unauthorizedCurrentAndOldRevision() async throws {
        let harness = try DownloadHarness(handler: songStub())
        let unauthorized = Locked(0)
        harness.manager.onUnauthorized = { unauthorized.update { $0 += 1 } }
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (_, job) = try await harness.started()

        // An old revision restarts instead of asking for a new key.
        let old = TransferJob(
            songID: job.songID,
            fileName: job.fileName,
            expectedBytes: job.expectedBytes,
            revision: job.revision - 1
        )
        harness.transfers.running = []
        harness.transfers.emit(.finished(old, status: 401, byteCount: 0))
        await poll { harness.transfers.starts.count == 2 }
        #expect(unauthorized.get() == 0)

        // The current revision asks for re-authentication.
        let (_, current) = try await harness.started(2)
        harness.emitFinished(current, status: 401)
        await poll { unauthorized.get() == 1 }
        #expect(unauthorized.get() == 1)
        await harness.shutdown()
    }

    /// A 403 refuses every transfer, shows a server error, and retry starts again.
    @Test func forbiddenRefusesAll() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1"), song("tr_2")])
        await poll { harness.transfers.starts.count == 2 }
        let job = harness.transfers.starts[0].1
        harness.emitFinished(job, status: 403)
        await poll {
            harness.manager.isRefused
                && harness.manager.items["tr_1"]?.state == .failed(.serverError)
                && harness.manager.items["tr_2"]?.state == .failed(.serverError)
        }
        #expect(harness.manager.isRefused)
        #expect(harness.manager.items["tr_1"]?.state == .failed(.serverError))
        #expect(harness.manager.items["tr_2"]?.state == .failed(.serverError))
        #expect(harness.transfers.cancels.contains(["tr_1", "tr_2"]))
        await harness.manager.waitUntilReconciled()
        #expect(harness.transfers.starts.count == 2)

        harness.manager.retry(.liked)
        await poll { harness.transfers.starts.count >= 4 }
        #expect(!harness.manager.isRefused)
        await harness.shutdown()
    }

    /// An unwanted finished file is deleted if it shows up after its list was removed.
    @Test func removalWhileFileMoves() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (_, job) = try await harness.started()
        harness.manager.remove(.liked)
        await poll { harness.transfers.cancels.contains(["tr_1"]) }
        try harness.writeFile(job.fileName, bytes: 400)
        harness.emitFinished(job, status: 200, byteCount: 400)
        await poll { !harness.manager.isWanted("tr_1") }
        await harness.manager.waitUntilReconciled()
        #expect(!FileManager.default.fileExists(
            atPath: harness.files.downloadsDirectory.appendingPathComponent(job.fileName).path
        ))
        #expect(try harness.library.downloads().isEmpty)
        #expect(harness.manager.done.isEmpty)
        await harness.shutdown()
    }

    /// An explicit remove deletes at once even while another transfer is running.
    @Test func explicitRemoveDeletesAtOnce() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(song: song("tr_1"))
        harness.manager.add(song: song("tr_2"))
        let (_, first) = try await harness.started()
        try await harness.complete(first, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }
        await poll { harness.transfers.starts.count == 2 }
        // tr_2's job may still run; removing tr_1's song must delete its file now.
        harness.manager.remove(songID: "tr_1")
        await poll { !harness.manager.done.contains("tr_1") }
        #expect(!FileManager.default.fileExists(
            atPath: harness.files.downloadsDirectory.appendingPathComponent("tr_1-400.flac").path
        ))
        await harness.shutdown()
    }

    /// A song dropped from a list is removed only once nothing is transferring any more.
    @Test func droppedSongWaitsForTransfers() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1"), song("tr_2")])
        let (_, first) = try await harness.started()
        try await harness.complete(first, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }
        await poll { harness.transfers.starts.count == 2 }
        let (_, second) = try await harness.started(2)
        let tr1URL = harness.files.downloadsDirectory.appendingPathComponent("tr_1-400.flac")

        // The list changes while tr_2 still transfers.
        try await harness.library.setDownloadSongs(key: "liked", songIDs: ["tr_2"], checkedAt: nil)
        await harness.manager.waitUntilReconciled()
        #expect(FileManager.default.fileExists(atPath: tr1URL.path))

        // Finishing the last transfer lets the dropped song go.
        try await harness.complete(second, bytes: 400)
        await poll {
            !FileManager.default.fileExists(atPath: tr1URL.path) && harness.manager.done == ["tr_2"]
        }
        #expect(!FileManager.default.fileExists(atPath: tr1URL.path))
        #expect(try harness.library.downloads().map(\.songID) == ["tr_2"])
        #expect(harness.manager.done == ["tr_2"])
        await harness.shutdown()
    }

    /// A song in two sources survives the removal of one.
    @Test func sharedSongSurvivesOneRemoval() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1")])
        harness.manager.add(.album("al_1"), songs: [song("tr_1")])
        let (_, job) = try await harness.started()
        try await harness.complete(job, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }

        harness.manager.remove(.liked)
        await poll { harness.manager.holders(of: "tr_1") == [.album("al_1")] }
        #expect(FileManager.default.fileExists(
            atPath: harness.files.downloadsDirectory.appendingPathComponent(job.fileName).path
        ))
        #expect(harness.manager.done.contains("tr_1"))
        await harness.shutdown()
    }

    /// Tracking an upgrade marks a download outdated; a new manager downloads the new file and swaps it in.
    @Test func outdatedSwapWithNewManager() async throws {
        let size = Locked<Int64>(400)
        let harness = try DownloadHarness(handler: songStub(size: { size.get() }))
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (_, first) = try await harness.started()
        try await harness.complete(first, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }
        let oldURL = harness.files.downloadsDirectory.appendingPathComponent("tr_1-400.flac")

        // The server has a better file; the old one stays until the new one arrives.
        size.set(500)
        harness.manager.apply(.trackUpgraded(songID: "tr_1", shift: 0, contentType: "audio/flac"))
        await poll { ((try? harness.library.keptSong(songID: "tr_1")) ?? nil)?.isOutdated == true }
        #expect(FileManager.default.fileExists(atPath: oldURL.path))

        // A new manager (as after a relaunch) picks up the outdated row.
        await harness.manager.stop()
        harness.transfers.running = []
        let replacement = harness.makeManager()
        try await harness.library.setDownloadSongs(key: "liked", songIDs: ["tr_1"], checkedAt: nil)
        let (_, second) = try await harness.started(2)
        #expect(second.fileName == "tr_1-500.flac")
        try harness.writeFile("tr_1-500.flac", bytes: 500)
        harness.emitFinished(second, status: 200, byteCount: 500)
        await poll {
            let row = (try? harness.library.keptSong(songID: "tr_1")) ?? nil
            return row?.fileName == "tr_1-500.flac" && row?.isOutdated == false
                && !FileManager.default.fileExists(atPath: oldURL.path)
        }
        let row = try #require(try harness.library.keptSong(songID: "tr_1"))
        #expect(row.fileName == "tr_1-500.flac")
        #expect(!row.isOutdated)
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(FileManager.default.fileExists(
            atPath: harness.files.downloadsDirectory.appendingPathComponent("tr_1-500.flac").path
        ))
        harness.manager = replacement
        await harness.shutdown()
    }

    /// A store whose reads fail deletes nothing.
    @Test func failedReadDeletesNothing() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (_, job) = try await harness.started()
        try await harness.complete(job, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }
        let fileURL = harness.files.downloadsDirectory.appendingPathComponent(job.fileName)
        harness.library.erase()
        try harness.writeFile(job.fileName, bytes: 400)
        await harness.manager.waitUntilReconciled()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(harness.transfers.cancels.isEmpty)
        await harness.shutdown()
    }

    /// A recreated library recovers finished files by their names and removes anything else.
    @Test func recreatedDatabaseRecovers() async throws {
        let server = StubServer(handler: songStub())
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hs-download-recover-\(UUID().uuidString)", isDirectory: true)
        let account = directory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent("acct", isDirectory: true)
        try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
        // A damaged database file makes the store replace it.
        try Data("not a database".utf8).write(to: account.appendingPathComponent("library.sqlite"))
        let library = LibraryStore(accountID: "acct", supportDirectory: directory, log: HSLog { _, _ in })
        defer {
            library.erase()
            try? FileManager.default.removeItem(at: directory)
        }
        #expect(library.wasRecreated)
        let files = SongFiles(accountID: "acct", cachesDirectory: directory, supportDirectory: directory, library: library)
        try FileManager.default.createDirectory(at: files.downloadsDirectory, withIntermediateDirectories: true)
        let good = files.downloadsDirectory.appendingPathComponent("tr_1-400.flac")
        let wrongSize = files.downloadsDirectory.appendingPathComponent("tr_2-400.flac")
        let junk = files.downloadsDirectory.appendingPathComponent("junk.flac")
        try Data(count: 400).write(to: good)
        try Data(count: 99).write(to: wrongSize)
        try Data(count: 5).write(to: junk)
        let transfers = FakeTransfers()
        let rest = RestClient(
            connection: ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c"),
            http: client
        )
        let manager = DownloadManager(
            library: library,
            files: files,
            transfers: transfers,
            rest: rest,
            clock: ManualClockTiming(ManualClock()),
            canDownload: true,
            canAcquire: true
        )
        manager.connected()
        await poll { manager.done.contains("tr_1") }
        #expect(manager.done.contains("tr_1"))
        #expect(manager.sources[.songs] == ["tr_1"])
        #expect(FileManager.default.fileExists(atPath: good.path))
        #expect(!FileManager.default.fileExists(atPath: wrongSize.path))
        #expect(!FileManager.default.fileExists(atPath: junk.path))
        #expect(manager.isWanted("tr_1"))
        #expect(transfers.starts.isEmpty)
        await manager.stop()
    }
    /// A complete playlist list replaces the source's ids; an incomplete one only adds unseen ids.
    @Test func receivedCompleteAndIncomplete() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.playlist("pl_1"), songs: [song("tr_1"), song("tr_2")])
        await poll { harness.manager.sources[.playlist("pl_1")] == ["tr_1", "tr_2"] }

        harness.manager.received(.playlist("pl_1"), songs: [song("tr_2"), song("tr_3")], isComplete: true)
        await poll { harness.manager.sources[.playlist("pl_1")] == ["tr_2", "tr_3"] }
        #expect(harness.manager.sources[.playlist("pl_1")] == ["tr_2", "tr_3"])

        harness.manager.received(.playlist("pl_1"), songs: [song("tr_1"), song("tr_2")], isComplete: false)
        await poll { harness.manager.sources[.playlist("pl_1")] == ["tr_2", "tr_3", "tr_1"] }
        #expect(harness.manager.sources[.playlist("pl_1")] == ["tr_2", "tr_3", "tr_1"])

        // A collection that is no source changes nothing.
        harness.manager.received(.liked, songs: [song("tr_9")], isComplete: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.manager.sources[.playlist("pl_1")] == ["tr_2", "tr_3", "tr_1"])
        #expect(harness.manager.sources[.liked] == nil)
        await harness.shutdown()
    }

    /// A playlist source missing from the list stays when the playlist still answers and is removed on notFound.
    @Test func playlistMissingFromListKeepsOrRemoves() async throws {
        let gone = Locked(false)
        let harness = try DownloadHarness(handler: { request in
            if request.path == "/rest/getPlaylist" {
                if gone.get() {
                    return StubResponse.data(
                        Data("""
                            {"subsonic-response":{"status":"failed","error":{"code":70,"message":"Playlist not found"}}}
                            """.utf8),
                        status: 200,
                        headers: ["Content-Type": "application/json"]
                    )
                }
                return StubResponse.data(
                    Data("""
                        {"subsonic-response":{"status":"ok","playlist":{"id":"pl_1","name":"Mix","entry":[]}}}
                        """.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return songStub()(request)
        })
        harness.manager.add(.playlist("pl_1"), songs: [song("tr_1")])
        await poll { harness.manager.sources[.playlist("pl_1")] == ["tr_1"] }

        harness.manager.playlistsRead([])
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.manager.sources[.playlist("pl_1")] == ["tr_1"])

        gone.set(true)
        harness.manager.playlistsRead([])
        await poll { harness.manager.sources[.playlist("pl_1")] == nil }
        #expect(harness.manager.sources[.playlist("pl_1")] == nil)
        await harness.shutdown()
    }

    /// Connecting refreshes an album source older than a day and adds the new songs.
    @Test func albumRefreshOnConnected() async throws {
        let requested = Locked<[SongCollection]>([])
        let harness = try DownloadHarness(handler: songStub())
        try await harness.library.saveDownloadSource(key: "album:al_1", songs: [song("tr_1")])
        try await harness.library.setDownloadSongs(key: "album:al_1", songIDs: ["tr_1"], checkedAt: 1)
        harness.manager.readList = { collection in
            requested.update { $0.append(collection) }
            await MainActor.run {
                harness.manager.received(collection, songs: [song("tr_1"), song("tr_2")], isComplete: false)
            }
            return nil
        }
        harness.manager.connected()
        await poll { harness.manager.sources[.album("al_1")] == ["tr_1", "tr_2"] }
        #expect(requested.get() == [.album("al_1")])
        #expect(harness.manager.sources[.album("al_1")] == ["tr_1", "tr_2"])
        await harness.shutdown()
    }

    /// Connecting re-reads the stored file of a single downloaded song and downloads it again when it changed.
    @Test func songsFileChangeMarksOutdated() async throws {
        let size = Locked<Int64>(400)
        let harness = try DownloadHarness(handler: songStub(size: { size.get() }))
        harness.manager.add(song: song("tr_1"))
        let (_, first) = try await harness.started()
        try await harness.complete(first, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }

        size.set(500)
        harness.manager.connected()
        let (_, second) = try await harness.started(2)
        #expect(second.fileName == "tr_1-500.flac")
        try harness.writeFile("tr_1-500.flac", bytes: 500)
        harness.emitFinished(second, status: 200, byteCount: 500)
        await poll { ((try? harness.library.keptSong(songID: "tr_1")) ?? nil)?.fileName == "tr_1-500.flac" }
        await harness.shutdown()
    }

    /// Connecting checks an unchanged album once; a second connect the same day leaves it alone.
    @Test func unchangedAlbumIsCheckedOnceADay() async throws {
        let requested = Locked<[SongCollection]>([])
        let harness = try DownloadHarness(handler: songStub())
        try await harness.library.saveDownloadSource(key: "album:al_1", songs: [song("tr_1")])
        try await harness.library.setDownloadSongs(key: "album:al_1", songIDs: ["tr_1"], checkedAt: 1)
        harness.manager.readList = { collection in
            requested.update { $0.append(collection) }
            await MainActor.run {
                harness.manager.received(collection, songs: [song("tr_1")], isComplete: true)
            }
            return nil
        }
        harness.manager.connected()
        await poll { requested.get() == [.album("al_1")] }
        await poll {
            let row = (try? harness.library.downloadSources())?.first
            return row?.checkedAt != 1
        }
        harness.manager.connected()
        try await Task.sleep(for: .milliseconds(200))
        #expect(requested.get() == [.album("al_1")])
        await harness.shutdown()
    }

    /// Connecting again while a replacement downloads keeps that transfer running.
    @Test func reconnectKeepsRunningReplacement() async throws {
        let size = Locked<Int64>(400)
        let harness = try DownloadHarness(handler: songStub(size: { size.get() }))
        harness.manager.add(song: song("tr_1"))
        let (_, first) = try await harness.started()
        try await harness.complete(first, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }

        size.set(500)
        harness.manager.connected()
        let (_, second) = try await harness.started(2)
        #expect(second.fileName == "tr_1-500.flac")
        harness.manager.connected()
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.transfers.starts.count == 2)
        #expect(harness.transfers.cancels.isEmpty)
        try harness.writeFile("tr_1-500.flac", bytes: 500)
        harness.emitFinished(second, status: 200, byteCount: 500)
        await poll { ((try? harness.library.keptSong(songID: "tr_1")) ?? nil)?.fileName == "tr_1-500.flac" }
        await harness.shutdown()
    }

    /// A song list read after the source was removed does not bring it back.
    @Test func readAfterRemoveKeepsSourceGone() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.playlist("pl_1"), songs: [song("tr_1")])
        await poll { harness.manager.sources[.playlist("pl_1")] == ["tr_1"] }
        harness.manager.remove(.playlist("pl_1"))
        await poll { harness.manager.sources[.playlist("pl_1")] == nil }
        harness.manager.received(.playlist("pl_1"), songs: [song("tr_1"), song("tr_2")], isComplete: true)
        await harness.manager.waitUntilReconciled()
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.manager.sources[.playlist("pl_1")] == nil)
        await harness.shutdown()
    }

    /// The summary counts finished songs in the progress of a source that is still downloading.
    @Test func summaryCountsFinishedSongs() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1"), song("tr_2")])
        let (_, first) = try await harness.started()
        try await harness.complete(first, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }
        let (_, second) = try await harness.started(2)
        harness.transfers.emit(.progress(second, received: 200, expected: 400))
        await poll { harness.manager.summary(of: .liked).fraction == 0.75 }
        #expect(harness.manager.summary(of: .liked).fraction == 0.75)
        await harness.shutdown()
    }

    /// Songs without a stored file are fetched in batches of fifty; a quota refusal midway waits the rest.
    @Test func fetchBatchesAndQuotaMidList() async throws {
        let batches = Locked<[[String]]>([])
        let retries = Locked<[Bool]>([])
        let admitted = Locked<Set<String>>([])
        let stub = songStub()
        let forbidden = Data("""
            {"subsonic-response":{"status":"failed","version":"1.16.1","error":
            {"code":50,"message":"Not authorized","hearthsoundReason":"quota-exceeded"}}}
            """.utf8)
        let harness = try DownloadHarness(handler: { request in
            if request.path.hasSuffix("/hsAcquire") {
                let ids = request.formValues.filter { $0.name == "id" }.map(\.value)
                let useRetry = request.formValues.contains { $0.name == "retry" && $0.value == "1" }
                var count = 0
                batches.update {
                    $0.append(ids)
                    count = $0.count
                }
                retries.update { $0.append(useRetry) }
                if count >= 2 {
                    return StubResponse.data(forbidden, status: 200, headers: ["Content-Type": "application/json"])
                }
                admitted.update { $0.formUnion(ids) }
                let list = ids.map {
                    #"{"id":"ac_\#($0)","targetId":"\#($0)","state":"downloading","percent":10}"#
                }.joined(separator: ",")
                return StubResponse.data(
                    Data(#"{"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[\#(list)]}}}"#.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            if request.path.hasSuffix("/hsGetAvailability") {
                let ids = request.formValues.filter { $0.name == "id" }.map(\.value)
                let list = ids.map { id -> String in
                    if admitted.get().contains(id) {
                        return #"{"id":"\#(id)","state":"acquiring","inLibrary":true,"acquisitionId":"ac_\#(id)"}"#
                    }
                    return #"{"id":"\#(id)","state":"remote","inLibrary":true}"#
                }.joined(separator: ",")
                return StubResponse.data(
                    Data(#"{"subsonic-response":{"status":"ok","availabilities":{"availability":[\#(list)]}}}"#.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return stub(request)
        })
        let songs = (1...60).map { song(String(format: "tr_cloud_%02d", $0)) }
        harness.manager.add(.liked, songs: songs)
        await poll {
            harness.manager.items.count == 60
                && harness.manager.items.values.contains { $0.state == .waiting(.quota) }
        }
        #expect(batches.get().map(\.count) == [50, 10])
        let first = try #require(batches.get().first)
        #expect(harness.manager.items[first[0]]?.state == .fetching(percent: 10))
        #expect(harness.manager.items[first[49]]?.state == .fetching(percent: 10))
        #expect(harness.manager.items["tr_cloud_51"]?.state == .waiting(.quota))
        #expect(harness.manager.items["tr_cloud_60"]?.state == .waiting(.quota))
        let quotaAt = try #require(harness.library.setting(Int64.self, key: DownloadManager.quotaKey))
        #expect(quotaAt > Int64(Date().timeIntervalSince1970 * 1000))

        #expect(retries.get() == [false, false])

        // A connect while the quota is used up sends no new request.
        harness.manager.connected()
        await harness.manager.waitUntilReconciled()
        try await Task.sleep(for: .milliseconds(250))
        #expect(batches.get().count == 2)
        #expect(harness.manager.items["tr_cloud_01"]?.state == .fetching(percent: 10))

        // Trying again asks once more, ignoring the cooldown.
        harness.manager.retry(.liked)
        await poll { batches.get().count == 3 }
        #expect(retries.get() == [false, false, true])
        await harness.shutdown()
    }

    /// A song that gained a stored file while the app was closed downloads as soon as a manager starts.
    @Test func fetchStoredWhileClosed() async throws {
        let stored = Locked(false)
        let stub = songStub()
        let remote = Data("""
            {"subsonic-response":{"status":"ok","song":{"id":"tr_far","title":"Far",
            "contentType":"","suffix":"","size":0,"duration":0,
            "hearthsound":{"availability":"remote","inLibrary":true}}}}
            """.utf8)
        let harness = try DownloadHarness(handler: { request in
            if request.path.hasSuffix("/hsAcquire") {
                let ids = request.formValues.filter { $0.name == "id" }.map(\.value)
                let list = ids.map {
                    #"{"id":"ac_\#($0)","targetId":"\#($0)","state":"downloading","percent":50}"#
                }.joined(separator: ",")
                return StubResponse.data(
                    Data(#"{"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[\#(list)]}}}"#.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            if request.path == "/rest/getSong" {
                if stored.get() { return stub(request) }
                return StubResponse.data(remote, status: 200, headers: ["Content-Type": "application/json"])
            }
            return StubResponse.data(Data(), status: 404)
        })
        harness.manager.add(.liked, songs: [song("tr_far")])
        await poll { harness.manager.items["tr_far"]?.state == .fetching(percent: 50) }
        #expect(harness.transfers.starts.isEmpty)

        // The app closed and the server finished the fetch.
        await harness.manager.stop()
        stored.set(true)
        let replacement = harness.makeManager()
        let (_, job) = try await harness.started()
        #expect(job.fileName == "tr_far-400.flac")
        #expect(replacement.items["tr_far"]?.state == .downloading(fraction: nil))
        await harness.shutdown()
    }

    /// A failed acquisition keeps its failure reason across a reconcile and a connect.
    @Test func fetchFailureReasonKept() async throws {
        let requests = Locked(0)
        let stub = songStub()
        let failed = Data("""
            {"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[
            {"id":"ac_1","targetId":"tr_cloud","state":"failed","failureReason":"no-candidates",
             "failureDetail":"Nothing found"}]}}}
            """.utf8)
        let harness = try DownloadHarness(handler: { request in
            if request.path.hasSuffix("/hsAcquire") {
                requests.update { $0 += 1 }
                return StubResponse.data(failed, status: 200, headers: ["Content-Type": "application/json"])
            }
            return stub(request)
        })
        harness.manager.add(.liked, songs: [song("tr_cloud")])
        await poll {
            if case .failed(.fetchFailed) = harness.manager.items["tr_cloud"]?.state { return true }
            return false
        }
        #expect(harness.manager.items["tr_cloud"]?.state == .failed(.fetchFailed("no-candidates")))
        await harness.manager.waitUntilReconciled()
        harness.manager.connected()
        try await Task.sleep(for: .milliseconds(250))
        #expect(harness.manager.items["tr_cloud"]?.state == .failed(.fetchFailed("no-candidates")))
        #expect(requests.get() == 1)
        #expect(harness.transfers.starts.isEmpty)
        await harness.shutdown()
    }

    /// A live acquisition update changes the fetched song's progress and failed state.
    @Test func acquisitionEventUpdatesFetchingSong() async throws {
        let stub = songStub()
        let harness = try DownloadHarness(handler: { request in
            if request.path.hasSuffix("/hsAcquire") {
                return StubResponse.data(
                    Data("""
                        {"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[
                        {"id":"ac_1","targetId":"tr_cloud","state":"searching"}]}}}
                        """.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return stub(request)
        })
        harness.manager.add(.liked, songs: [song("tr_cloud")])
        await poll { harness.manager.items["tr_cloud"]?.state == .fetching(percent: nil) }

        harness.manager.apply(.acquisitionUpdated(acquisition(
            id: "ac_1", target: "tr_cloud", state: .downloading, percent: 40
        )))
        #expect(harness.manager.items["tr_cloud"]?.state == .fetching(percent: 40))

        harness.manager.apply(.acquisitionUpdated(acquisition(
            id: "ac_1", target: "tr_cloud", state: .failed, reason: .verificationFailed
        )))
        #expect(
            harness.manager.items["tr_cloud"]?.state == .failed(.fetchFailed(FailureReason.verificationFailed.rawValue))
        )
        await harness.shutdown()
    }

    /// A song with no acquisition any more is requested once more, then fails with no candidates.
    @Test func availabilityResyncRequestsAgainThenFails() async throws {
        let acquires = Locked(0)
        let stub = songStub()
        let harness = try DownloadHarness(handler: { request in
            if request.path.hasSuffix("/hsAcquire") {
                var count = 0
                acquires.update {
                    $0 += 1
                    count = $0
                }
                if count >= 2 {
                    return StubResponse.data(
                        Data(#"{"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[]}}}"#.utf8),
                        status: 200,
                        headers: ["Content-Type": "application/json"]
                    )
                }
                return StubResponse.data(
                    Data("""
                        {"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[
                        {"id":"ac_1","targetId":"tr_cloud","state":"downloading","percent":30}]}}}
                        """.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            if request.path.hasSuffix("/hsGetAvailability") {
                return StubResponse.data(
                    Data("""
                        {"subsonic-response":{"status":"ok","availabilities":{"availability":[
                        {"id":"tr_cloud","state":"remote","inLibrary":true}]}}}
                        """.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return stub(request)
        })
        harness.manager.add(.liked, songs: [song("tr_cloud")])
        await poll { harness.manager.items["tr_cloud"]?.state == .fetching(percent: 30) }

        await harness.manager.refreshNow()
        #expect(acquires.get() == 2)
        #expect(harness.manager.items["tr_cloud"]?.state == .fetching(percent: 30))
        await harness.manager.refreshNow()
        #expect(harness.manager.items["tr_cloud"]?.state == .failed(.fetchFailed("no-candidates")))
        #expect(acquires.get() == 2)
        await harness.shutdown()
    }

    /// An acquiring state without an acquisition id stays fetching; a stored event then starts the transfer.
    @Test func acquiringWithoutIDStaysFetchingThenTransfers() async throws {
        let stored = Locked(false)
        let stub = songStub()
        let remote = Data("""
            {"subsonic-response":{"status":"ok","song":{"id":"tr_far","title":"Far",
            "contentType":"","suffix":"","size":0,"duration":0,
            "hearthsound":{"availability":"remote","inLibrary":true}}}}
            """.utf8)
        let harness = try DownloadHarness(handler: { request in
            if request.path.hasSuffix("/hsAcquire") {
                let ids = request.formValues.filter { $0.name == "id" }.map(\.value)
                let list = ids.map {
                    #"{"id":"ac_\#($0)","targetId":"\#($0)","state":"queued"}"#
                }.joined(separator: ",")
                return StubResponse.data(
                    Data(#"{"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[\#(list)]}}}"#.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            if request.path.hasSuffix("/hsGetAvailability") {
                let state = stored.get() ? "local" : "acquiring"
                return StubResponse.data(
                    Data("""
                        {"subsonic-response":{"status":"ok","availabilities":{"availability":[
                        {"id":"tr_far","state":"\(state)","inLibrary":true}]}}}
                        """.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            if request.path == "/rest/getSong" {
                if stored.get() { return stub(request) }
                return StubResponse.data(remote, status: 200, headers: ["Content-Type": "application/json"])
            }
            return StubResponse.data(Data(), status: 404)
        })
        harness.manager.add(.liked, songs: [song("tr_far")])
        await poll { harness.manager.items["tr_far"]?.state == .fetching(percent: nil) }

        // Joined to another job without an acquisition id: never fails while the server is fetching it.
        await harness.manager.refreshNow()
        await harness.manager.refreshNow()
        await harness.manager.refreshNow()
        #expect(harness.manager.items["tr_far"]?.state == .fetching(percent: nil))
        #expect(harness.transfers.starts.isEmpty)

        stored.set(true)
        harness.manager.apply(.trackAvailability(songID: "tr_far", availability: .local))
        let (_, job) = try await harness.started()
        #expect(job.songID == "tr_far")
        await harness.shutdown()
    }

    /// A deleted song fails as not on the server while the rest of its batch is fetched.
    @Test func deletedSongDoesNotBlockBatch() async throws {
        let stub = songStub()
        let harness = try DownloadHarness(handler: { request in
            if request.path == "/rest/getSong" {
                if request.formValues.contains(where: { $0.name == "id" && $0.value == "tr_gone" }) {
                    return StubResponse.data(
                        Data("""
                            {"subsonic-response":{"status":"failed","error":{"code":70,"message":"Song not found"}}}
                            """.utf8),
                        status: 200,
                        headers: ["Content-Type": "application/json"]
                    )
                }
            }
            if request.path.hasSuffix("/hsAcquire") {
                let ids = request.formValues.filter { $0.name == "id" }.map(\.value)
                let list = ids.map {
                    #"{"id":"ac_\#($0)","targetId":"\#($0)","state":"downloading","percent":10}"#
                }.joined(separator: ",")
                return StubResponse.data(
                    Data(#"{"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[\#(list)]}}}"#.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return stub(request)
        })
        harness.manager.add(.liked, songs: [song("tr_cloud"), song("tr_gone")])
        await poll {
            if case .failed(.notOnServer) = harness.manager.items["tr_gone"]?.state { return true }
            return false
        }
        await poll { harness.manager.items["tr_cloud"]?.state == .fetching(percent: 10) }
        let acquireRequests = harness.server.requests.filter { $0.path.hasSuffix("/hsAcquire") }
        #expect(acquireRequests.count == 1)
        let sent = acquireRequests.first?.formValues.filter { $0.name == "id" }.map(\.value) ?? []
        #expect(sent == ["tr_cloud"])
        await harness.shutdown()
    }

    /// A batch the server refuses as unknown is asked again one song at a time.
    @Test func unknownIDInBatchIsSentAlone() async throws {
        let stub = songStub()
        let harness = try DownloadHarness(handler: { request in
            if request.path.hasSuffix("/hsAcquire") {
                let ids = request.formValues.filter { $0.name == "id" }.map(\.value)
                if ids.contains("tr_cloud_bad") {
                    return StubResponse.data(
                        Data("""
                            {"subsonic-response":{"status":"failed","error":{"code":70,"message":"Not found"}}}
                            """.utf8),
                        status: 200,
                        headers: ["Content-Type": "application/json"]
                    )
                }
                let list = ids.map {
                    #"{"id":"ac_\#($0)","targetId":"\#($0)","state":"downloading","percent":10}"#
                }.joined(separator: ",")
                return StubResponse.data(
                    Data(#"{"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[\#(list)]}}}"#.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return stub(request)
        })
        harness.manager.add(.liked, songs: [song("tr_cloud_bad"), song("tr_cloud")])
        await poll {
            if case .failed(.notOnServer) = harness.manager.items["tr_cloud_bad"]?.state { return true }
            return false
        }
        await poll { harness.manager.items["tr_cloud"]?.state == .fetching(percent: 10) }
        #expect(harness.manager.items["tr_cloud_bad"]?.state == .failed(.notOnServer))
        await harness.shutdown()
    }

    /// A quota refusal midway through one batch keeps the songs admitted before it fetching.
    @Test func quotaMidBatchKeepsAdmittedSongs() async throws {
        let stub = songStub()
        let forbidden = Data("""
            {"subsonic-response":{"status":"failed","version":"1.16.1","error":
            {"code":50,"message":"Not authorized","hearthsoundReason":"quota-exceeded"}}}
            """.utf8)
        let harness = try DownloadHarness(handler: { request in
            if request.path.hasSuffix("/hsAcquire") {
                return StubResponse.data(forbidden, status: 200, headers: ["Content-Type": "application/json"])
            }
            if request.path.hasSuffix("/hsGetAvailability") {
                let ids = request.formValues.filter { $0.name == "id" }.map(\.value)
                let list = ids.map { id -> String in
                    if id == "tr_cloud_1" {
                        return #"{"id":"\#(id)","state":"acquiring","inLibrary":true,"acquisitionId":"ac_1"}"#
                    }
                    return #"{"id":"\#(id)","state":"remote","inLibrary":true}"#
                }.joined(separator: ",")
                return StubResponse.data(
                    Data(#"{"subsonic-response":{"status":"ok","availabilities":{"availability":[\#(list)]}}}"#.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return stub(request)
        })
        harness.manager.add(.liked, songs: [song("tr_cloud_1"), song("tr_cloud_2")])
        await poll {
            harness.manager.items["tr_cloud_1"]?.state == .fetching(percent: nil)
                && harness.manager.items["tr_cloud_2"]?.state == .waiting(.quota)
        }
        #expect(harness.manager.items["tr_cloud_1"]?.state == .fetching(percent: nil))
        #expect(harness.manager.items["tr_cloud_2"]?.state == .waiting(.quota))
        await harness.shutdown()
    }

    /// Removing a list while its first fetch batch is on the wire sends no further request.
    @Test func removingListStopsFurtherBatches() async throws {
        let gate = DispatchSemaphore(value: 0)
        let batches = Locked(0)
        let stub = songStub()
        let harness = try DownloadHarness(handler: { request in
            if request.path.hasSuffix("/hsAcquire") {
                batches.update { $0 += 1 }
                gate.wait()
                let ids = request.formValues.filter { $0.name == "id" }.map(\.value)
                let list = ids.map {
                    #"{"id":"ac_\#($0)","targetId":"\#($0)","state":"downloading","percent":10}"#
                }.joined(separator: ",")
                return StubResponse.data(
                    Data(#"{"subsonic-response":{"status":"ok","acquisitions":{"acquisition":[\#(list)]}}}"#.utf8),
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            return stub(request)
        })
        let songs = (1...60).map { song(String(format: "tr_cloud_%02d", $0)) }
        harness.manager.add(.liked, songs: songs)
        await poll { batches.get() == 1 }
        harness.manager.remove(.liked)
        await poll { harness.manager.sources[.liked] == nil }
        gate.signal()
        try await Task.sleep(for: .milliseconds(300))
        #expect(batches.get() == 1)
        await harness.shutdown()
    }

    /// The download limit blocks a song exactly over it and lets it start when the limit is raised.
    @Test func downloadLimitBlocksAndResumesWhenRaised() async throws {
        let harness = try DownloadHarness(handler: songStub())
        try await harness.library.setSetting(Int64(399), key: DownloadManager.limitKey)
        harness.manager.add(.liked, songs: [song("tr_1")])
        await poll { harness.manager.items["tr_1"]?.state == .waiting(.limit) }
        #expect(harness.manager.items["tr_1"]?.state == .waiting(.limit))
        #expect(harness.transfers.starts.isEmpty)

        // Exactly at the limit: the song fits.
        try await harness.library.setSetting(Int64(400), key: DownloadManager.limitKey)
        harness.manager.settingsChanged()
        let (_, first) = try await harness.started()
        try await harness.complete(first, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }

        harness.manager.add(.liked, songs: [song("tr_1"), song("tr_2")])
        await poll { harness.manager.items["tr_2"]?.state == .waiting(.limit) }
        #expect(harness.manager.items["tr_2"]?.state == .waiting(.limit))
        #expect(harness.transfers.starts.count == 1)

        try await harness.library.setSetting(Int64(800), key: DownloadManager.limitKey)
        harness.manager.settingsChanged()
        let (_, second) = try await harness.started(2)
        #expect(second.songID == "tr_2")
        await harness.shutdown()
    }

    /// A phone without enough free space waits for space and starts when space frees up.
    @Test func lowSpaceWaitsForRoom() async throws {
        let available = Locked<Int64>(500_000_400)
        let harness = try DownloadHarness(autoStart: false, handler: songStub())
        harness.manager = harness.makeManager(availableBytes: { available.get() })
        harness.manager.add(song: song("tr_1"))
        await poll { harness.manager.items["tr_1"]?.state == .waiting(.space) }
        #expect(harness.manager.items["tr_1"]?.state == .waiting(.space))
        #expect(harness.transfers.starts.isEmpty)

        available.set(1_000_000_000)
        harness.manager.settingsChanged()
        let (_, job) = try await harness.started()
        #expect(job.songID == "tr_1")
        await harness.shutdown()
    }

    /// Turning cellular downloads on and off restarts the waiting transfers.
    @Test func cellularSettingRestartsTransfers() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.networkChanged(NetworkPath(isSatisfied: true, isExpensive: true))
        harness.manager.add(.liked, songs: [song("tr_1")])
        await poll { harness.manager.items["tr_1"]?.state == .waiting(.wifi) }
        #expect(harness.transfers.starts.isEmpty)

        try await harness.library.setSetting(true, key: DownloadManager.cellularKey)
        harness.manager.settingsChanged()
        let (_, first) = try await harness.started()
        #expect(first.songID == "tr_1")

        try await harness.library.setSetting(false, key: DownloadManager.cellularKey)
        harness.manager.settingsChanged()
        await poll { harness.manager.items["tr_1"]?.state == .waiting(.wifi) }
        #expect(harness.transfers.cancels.contains(["tr_1"]))

        try await harness.library.setSetting(true, key: DownloadManager.cellularKey)
        harness.manager.settingsChanged()
        let (_, resumed) = try await harness.started(2)
        #expect(resumed.songID == "tr_1")
        await harness.shutdown()
    }

    /// Download quality picks a transcode only for files the engine plays raw above 256 kbit/s.
    @Test func downloadDeliveryByQuality() {
        func file(_ contentType: String, _ suffix: String, kbps: Double) -> StoredFile {
            StoredFile(
                contentType: contentType,
                suffix: suffix,
                size: Int64(kbps * 1000 / 8 * 100),
                duration: 100
            )
        }
        let flac = file("audio/flac", "flac", kbps: 900)
        #expect(FormatPolicy.downloadDelivery(for: flac, quality: .original) == .raw)
        #expect(FormatPolicy.downloadDelivery(for: flac, quality: .smaller) == .transcode)
        let mp3 = file("audio/mpeg", "mp3", kbps: 128)
        #expect(FormatPolicy.downloadDelivery(for: mp3, quality: .original) == .raw)
        #expect(FormatPolicy.downloadDelivery(for: mp3, quality: .smaller) == .raw)
        let opus = file("audio/ogg", "opus", kbps: 160)
        #expect(FormatPolicy.downloadDelivery(for: opus, quality: .original) == .raw)
        #expect(FormatPolicy.downloadDelivery(for: opus, quality: .smaller) == .raw)
        let wavpack = file("audio/wavpack", "wv", kbps: 700)
        #expect(FormatPolicy.downloadDelivery(for: wavpack, quality: .original) == .transcode)
        #expect(FormatPolicy.downloadDelivery(for: wavpack, quality: .smaller) == .transcode)
    }

    /// Removing all downloads deletes the sources, rows and files at once.
    @Test func removeAllDownloadsDeletesEverything() async throws {
        let harness = try DownloadHarness(handler: songStub())
        harness.manager.add(.liked, songs: [song("tr_1")])
        let (_, job) = try await harness.started()
        try await harness.complete(job, bytes: 400)
        await poll { harness.manager.done.contains("tr_1") }
        let file = harness.files.downloadsDirectory.appendingPathComponent("tr_1-400.flac")

        await harness.manager.removeAll()
        await poll { harness.manager.sources.isEmpty && harness.manager.done.isEmpty }
        #expect(harness.manager.sources.isEmpty)
        #expect(harness.manager.done.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try harness.library.downloadSources().isEmpty)
        #expect(try harness.library.downloads().isEmpty)
        await harness.shutdown()
    }

}

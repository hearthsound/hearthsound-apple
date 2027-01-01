// SPDX-License-Identifier: MPL-2.0
// BackgroundDownloads: a background URL session that downloads audio files to a folder.
import Foundation
import HSModel

/// A download to run in a background URL session.
package struct TransferJob: Codable, Hashable, Sendable {
    /// The song's client id.
    package let songID: String
    /// The file name in the downloads folder.
    package let fileName: String
    /// The size the finished file must have, when known.
    package let expectedBytes: Int64?
    /// The connection revision the transfer was started with.
    package let revision: Int

    /// Creates a transfer job.
    package init(songID: String, fileName: String, expectedBytes: Int64?, revision: Int) {
        self.songID = songID
        self.fileName = fileName
        self.expectedBytes = expectedBytes
        self.revision = revision
    }
}

/// What a background download session reports.
package enum TransferEvent: Sendable {
    /// The transfer received more bytes.
    case progress(TransferJob, received: Int64, expected: Int64?)
    /// The transfer finished, with the server's HTTP status and the file's size.
    case finished(TransferJob, status: Int, byteCount: Int64)
    /// The transfer failed.
    case failed(TransferJob, HSError)
    /// The session has no more events to deliver right now.
    case drained
}

/// Runs download transfers for the download manager.
package protocol DownloadTransferring: AnyObject, Sendable {
    /// A stream of every transfer event.
    func events() -> AsyncStream<TransferEvent>
    /// Starts a transfer for one job.
    func start(_ request: URLRequest, job: TransferJob)
    /// The jobs whose tasks are still running in the session.
    func running() async -> [TransferJob]
    /// Cancels every running transfer of the given songs.
    func cancel(songIDs: Set<String>) async
    /// Cancels everything and invalidates the session.
    func invalidate() async
}

/// A background URL session downloading files into the downloads folder.
///
/// The job is kept as JSON in the task's description, so a task the system
/// relaunches the app for is still known. Trust failures are kept locally
/// instead of in the shared `TrustPolicy`, because two sessions reuse task numbers.
package final class BackgroundDownloads: NSObject, DownloadTransferring, @unchecked Sendable {
    /// One finished transfer's state, from the download callback to completion.
    private struct TaskState {
        let job: TransferJob
        let status: Int
        let byteCount: Int64
        let moved: Bool
        let sizeMismatch: Bool
    }

    private let directory: URL
    private let trustPolicy: TrustPolicy
    private let log: HSLog
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<TransferEvent>.Continuation] = [:]
    private var taskStates: [Int: TaskState] = [:]
    private var taskTrustFailures: [Int: TrustPolicy.RecordedTrust] = [:]
    private var queuedTrustFailures: [TrustPolicy.RecordedTrust] = []
    private var lastQueuedTrust: TrustPolicy.RecordedTrust?
    private var cancelling: Set<Int> = []
    private var didBecomeInvalid = false
    private var isInvalidating = false
    private var invalidated: CheckedContinuation<Void, Never>?
    private var session: URLSession!

    /// Creates a background download session.
    ///
    /// - Parameters:
    ///   - identifier: The session's bundle-scoped identifier.
    ///   - directory: The downloads folder finished files are moved into.
    ///   - trustPolicy: The certificate policy.
    ///   - log: The package log.
    package init(identifier: String, directory: URL, trustPolicy: TrustPolicy, log: HSLog = .live) {
        self.directory = directory
        self.trustPolicy = trustPolicy
        self.log = log
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.httpMaximumConnectionsPerHost = 3
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "app.hearthsound.downloads"
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    /// A stream of every transfer event.
    package func events() -> AsyncStream<TransferEvent> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock()
            if didBecomeInvalid {
                lock.unlock()
                continuation.finish()
                return
            }
            continuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.continuations.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }

    /// Starts a transfer for one job, unless the session was invalidated.
    package func start(_ request: URLRequest, job: TransferJob) {
        let usable: Bool = lock.withLock { !didBecomeInvalid && !isInvalidating }
        guard usable else { return }
        guard let data = try? JSONEncoder().encode(job), let text = String(data: data, encoding: .utf8) else {
            emit(.failed(job, .decoding))
            return
        }
        let task = session.downloadTask(with: request)
        task.taskDescription = text
        task.resume()
    }

    /// The jobs whose tasks are still running in the session.
    package func running() async -> [TransferJob] {
        let tasks: [URLSessionTask] = await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                continuation.resume(returning: tasks)
            }
        }
        let active: [URLSessionTask] = lock.withLock {
            tasks.filter { !cancelling.contains($0.taskIdentifier) }
        }
        return active.compactMap { Self.job(from: $0.taskDescription) }
    }

    /// Cancels every running transfer of the given songs.
    package func cancel(songIDs: Set<String>) async {
        guard !songIDs.isEmpty else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.getAllTasks { [weak self] tasks in
                for task in tasks {
                    if let job = Self.job(from: task.taskDescription), songIDs.contains(job.songID) {
                        if let self {
                            self.lock.withLock { _ = self.cancelling.insert(task.taskIdentifier) }
                        }
                        task.cancel()
                    }
                }
                continuation.resume()
            }
        }
    }

    /// Cancels everything and invalidates the session.
    package func invalidate() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if didBecomeInvalid || isInvalidating {
                lock.unlock()
                continuation.resume()
                return
            }
            isInvalidating = true
            invalidated = continuation
            lock.unlock()
            session.invalidateAndCancel()
        }
    }

    /// Sends one event to every listener.
    private func emit(_ event: TransferEvent) {
        lock.lock()
        let listeners = Array(continuations.values)
        lock.unlock()
        for listener in listeners {
            listener.yield(event)
        }
    }

    /// Removes and returns the trust failure for a task, or the next queued one.
    private func takeTrustFailure(forTask identifier: Int) -> TrustPolicy.RecordedTrust? {
        lock.lock()
        defer { lock.unlock() }
        if let recorded = taskTrustFailures.removeValue(forKey: identifier) {
            return recorded
        }
        if !queuedTrustFailures.isEmpty {
            let recorded = queuedTrustFailures.removeFirst()
            lastQueuedTrust = queuedTrustFailures.last ?? recorded
            return recorded
        }
        return nil
    }

    /// The last session-level trust failure, for tasks the system cancels because the same
    /// challenge was refused for another task.
    private func lastSessionTrustFailure() -> TrustPolicy.RecordedTrust? {
        lock.withLock { lastQueuedTrust }
    }

    /// Records a trust failure for a task or the session.
    private func recordTrustFailure(_ recorded: TrustPolicy.RecordedTrust, taskIdentifier: Int?) {
        lock.lock()
        if let taskIdentifier {
            taskTrustFailures[taskIdentifier] = recorded
        } else {
            queuedTrustFailures.append(recorded)
            lastQueuedTrust = recorded
        }
        lock.unlock()
    }

    /// The job stored in a task's description.
    private static func job(from description: String?) -> TransferJob? {
        guard let description, let data = description.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TransferJob.self, from: data)
    }

    /// The size of a file in bytes.
    private static func fileSize(_ url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber
        else { return 0 }
        return size.int64Value
    }

    /// Answers a server trust challenge and remembers a failed one.
    private func handle(
        challenge: URLAuthenticationChallenge,
        taskIdentifier: Int?,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let result = trustPolicy.evaluate(
            trust: trust,
            host: challenge.protectionSpace.host,
            port: challenge.protectionSpace.port,
            taskIdentifier: nil
        )
        if let recorded = result.2 {
            recordTrustFailure(recorded, taskIdentifier: taskIdentifier)
        }
        completionHandler(result.0, result.1)
    }
}

extension BackgroundDownloads: URLSessionDownloadDelegate {
    /// Moves a finished, valid download into the downloads folder.
    package func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let job = Self.job(from: downloadTask.taskDescription) else { return }
        let response = downloadTask.response as? HTTPURLResponse
        let status = response?.statusCode ?? 0
        let size = Self.fileSize(location)
        var moved = false
        var sizeMismatch = false
        if status == 200 || status == 206 {
            if let expected = job.expectedBytes, expected != size {
                sizeMismatch = true
            } else {
                let destination = directory.appendingPathComponent(job.fileName)
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: location, to: destination)
                    ProtectedDirectory.protectFile(at: destination)
                    moved = true
                } catch {
                    log.error("A downloaded file could not be moved into place")
                }
            }
        }
        lock.lock()
        taskStates[downloadTask.taskIdentifier] = TaskState(
            job: job,
            status: status,
            byteCount: size,
            moved: moved,
            sizeMismatch: sizeMismatch
        )
        lock.unlock()
    }

    /// Reports progress of a running download.
    package func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let job = Self.job(from: downloadTask.taskDescription) else { return }
        let expected: Int64? = totalBytesExpectedToWrite > 0
            ? totalBytesExpectedToWrite
            : job.expectedBytes
        emit(.progress(job, received: totalBytesWritten, expected: expected))
    }
}

extension BackgroundDownloads: URLSessionTaskDelegate {
    /// Reports a finished or failed transfer.
    package func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        let identifier = task.taskIdentifier
        lock.lock()
        cancelling.remove(identifier)
        let state = taskStates.removeValue(forKey: identifier)
        lock.unlock()
        guard let job = state?.job ?? Self.job(from: task.taskDescription) else { return }
        if let error {
            let mapped: HSError
            let transport = TransportErrors.map(error)
            if let recorded = takeTrustFailure(forTask: identifier) {
                mapped = .untrustedCertificate(recorded.details, changed: recorded.changed)
            } else if transport == .cancelled, let recorded = lastSessionTrustFailure() {
                mapped = .untrustedCertificate(recorded.details, changed: recorded.changed)
            } else {
                mapped = transport
            }
            emit(.failed(job, mapped))
            return
        }
        lock.withLock { lastQueuedTrust = nil }
        guard let state else {
            emit(.failed(job, .decoding))
            return
        }
        if state.sizeMismatch {
            emit(.failed(job, .decoding))
        } else if state.moved || (state.status != 200 && state.status != 206) {
            emit(.finished(job, status: state.status, byteCount: state.byteCount))
        } else {
            emit(.failed(job, .decoding))
        }
    }

    /// Answers a task-level server trust challenge.
    package func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handle(challenge: challenge, taskIdentifier: task.taskIdentifier, completionHandler: completionHandler)
    }

    /// Follows redirects only within the same scheme, host and port.
    package func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let origin = task.originalRequest?.url ?? task.currentRequest?.url
        if let origin, let destination = request.url, HTTPClient.sameOrigin(origin, destination) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

extension BackgroundDownloads: URLSessionDelegate {
    /// Answers a session-level server trust challenge.
    package func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handle(challenge: challenge, taskIdentifier: nil, completionHandler: completionHandler)
    }

    /// Reports that the session has no more events to deliver.
    package func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        emit(.drained)
    }

    /// Finishes every event stream and resumes a waiting `invalidate()`.
    package func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        lock.lock()
        didBecomeInvalid = true
        let waiting = invalidated
        invalidated = nil
        let listeners = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for listener in listeners {
            listener.finish()
        }
        waiting?.resume()
    }
}

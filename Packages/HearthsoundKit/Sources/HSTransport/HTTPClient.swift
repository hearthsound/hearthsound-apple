// SPDX-License-Identifier: MPL-2.0
// HTTPClient: HTTP over URLSessionDataDelegate with streaming chunks, trust handling and log redaction.
import Foundation
import HSModel

/// One streaming HTTP response.
package final class HTTPStream: @unchecked Sendable {
    /// The response headers.
    package let response: HTTPURLResponse
    /// The response body chunks.
    package let chunks: AsyncThrowingStream<Data, any Error>
    private let cancelHandler: @Sendable () -> Void

    /// Creates a stream from an active data task.
    init(
        response: HTTPURLResponse,
        chunks: AsyncThrowingStream<Data, any Error>,
        cancel: @escaping @Sendable () -> Void
    ) {
        self.response = response
        self.chunks = chunks
        self.cancelHandler = cancel
    }

    /// Cancels the request; the chunk stream ends with `HSError.cancelled`.
    package func cancel() {
        cancelHandler()
    }
}

/// An ephemeral HTTP client over `URLSessionDataDelegate`.
///
/// It keeps no cookie storage, no URL cache and no cookie handling. Non-2xx
/// responses are returned as responses, not errors. Redirects are followed
/// only within the same scheme, host and port. Logs carry only the method, a
/// `RedactedURL`, the status and the elapsed time.
package final class HTTPClient: NSObject, @unchecked Sendable {
    /// A complete response: the body and the HTTP response.
    package typealias DataResponse = (Data, HTTPURLResponse)

    /// In-flight state of one complete data task.
    private final class DataTaskState: @unchecked Sendable {
        let request: URLRequest
        let limit: Int
        let started: UInt64
        var continuation: CheckedContinuation<DataResponse, any Error>?
        var response: HTTPURLResponse?
        var buffer = Data()
        var limitExceeded = false

        init(request: URLRequest, limit: Int, started: UInt64) {
            self.request = request
            self.limit = limit
            self.started = started
        }
    }

    /// In-flight state of one streaming data task.
    private final class StreamTaskState: @unchecked Sendable {
        let request: URLRequest
        let started: UInt64
        let continuation: AsyncThrowingStream<Data, any Error>.Continuation
        var responseContinuation: CheckedContinuation<HTTPURLResponse, any Error>?
        var statusCode: Int?

        init(
            request: URLRequest,
            started: UInt64,
            continuation: AsyncThrowingStream<Data, any Error>.Continuation
        ) {
            self.request = request
            self.started = started
            self.continuation = continuation
        }
    }

    private let trustPolicy: TrustPolicy
    private let log: HSLog
    private let lock = NSLock()
    private var session: URLSession!
    private var isInvalidated = false
    private var dataStates: [Int: DataTaskState] = [:]
    private var streamStates: [Int: StreamTaskState] = [:]

    /// Creates a client.
    ///
    /// - Parameters:
    ///   - trustPolicy: The pins and certificate records to consult.
    ///   - log: The log to write request summaries to.
    package init(trustPolicy: TrustPolicy = TrustPolicy(), log: HSLog = .live) {
        self.trustPolicy = trustPolicy
        self.log = log
        super.init()

        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "app.hearthsound.HTTPClient"

        self.session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Invalidates the session and cancels its tasks.
    ///
    /// Requests started afterwards fail with `HSError.cancelled`.
    package func invalidate() {
        lock.lock()
        isInvalidated = true
        lock.unlock()
        session.invalidateAndCancel()
    }

    /// Creates a task, because `URLSession` raises an exception once invalidated.
    ///
    /// - Parameter request: The request to send.
    /// - Returns: The suspended task.
    /// - Throws: `HSError.cancelled` when the client was invalidated.
    private func makeTask(for request: URLRequest) throws -> URLSessionDataTask {
        lock.lock()
        defer { lock.unlock() }
        guard !isInvalidated else { throw HSError.cancelled }
        return session.dataTask(with: request)
    }

    /// Sends a request and returns the complete body and the response.
    ///
    /// Non-2xx responses are returned normally. A body larger than `limit`
    /// fails with `HSError.invalid`.
    ///
    /// - Parameters:
    ///   - request: The request to send.
    ///   - limit: The largest body accepted, in bytes.
    /// - Returns: The body and the HTTP response.
    /// - Throws: An `HSError` when the request fails before a response completes.
    package func data(for request: URLRequest, limit: Int = 32 << 20) async throws -> DataResponse {
        let task = try makeTask(for: request)
        let identifier = task.taskIdentifier
        let state = DataTaskState(
            request: request,
            limit: limit,
            started: DispatchTime.now().uptimeNanoseconds
        )
        registerDataState(state, identifier: identifier)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DataResponse, any Error>) in
                lock.lock()
                if Task.isCancelled || isInvalidated {
                    dataStates.removeValue(forKey: identifier)
                    lock.unlock()
                    task.cancel()
                    continuation.resume(throwing: HSError.cancelled)
                    return
                }
                state.continuation = continuation
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Starts a request and returns once the response headers arrive.
    ///
    /// The body chunks arrive through `HTTPStream.chunks` as they are read.
    ///
    /// - Parameter request: The request to send.
    /// - Returns: The response and the chunk stream.
    /// - Throws: An `HSError` when the request fails before a response arrives.
    package func stream(for request: URLRequest) async throws -> HTTPStream {
        let task = try makeTask(for: request)
        let identifier = task.taskIdentifier
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        let state = StreamTaskState(
            request: request,
            started: DispatchTime.now().uptimeNanoseconds,
            continuation: continuation
        )
        continuation.onTermination = { _ in
            task.cancel()
        }
        registerStreamState(state, identifier: identifier)

        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (responseContinuation: CheckedContinuation<HTTPURLResponse, any Error>) in
                lock.lock()
                if Task.isCancelled || isInvalidated {
                    streamStates.removeValue(forKey: identifier)
                    lock.unlock()
                    task.cancel()
                    continuation.finish(throwing: HSError.cancelled)
                    responseContinuation.resume(throwing: HSError.cancelled)
                    return
                }
                state.responseContinuation = responseContinuation
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        return HTTPStream(response: response, chunks: stream) {
            task.cancel()
        }
    }

    /// Registers a data task state before its task is resumed.
    private func registerDataState(_ state: DataTaskState, identifier: Int) {
        lock.lock()
        dataStates[identifier] = state
        lock.unlock()
    }

    /// Registers a stream task state before its task is resumed.
    private func registerStreamState(_ state: StreamTaskState, identifier: Int) {
        lock.lock()
        streamStates[identifier] = state
        lock.unlock()
    }

    /// Logs one completed request through the redacted URL.
    private func logRequest(_ request: URLRequest, status: Int?, elapsedMilliseconds: Int) {
        guard let url = request.url else { return }
        let method = request.httpMethod ?? "GET"
        let statusText = status.map(String.init) ?? "-"
        log.debug("\(method) \(RedactedURL(url)) \(statusText) \(elapsedMilliseconds)ms")
    }

    /// Maps a transport error to an `HSError` without keeping the URL.
    private func mapTransportError(_ error: any Error, taskIdentifier: Int) -> HSError {
        if let recorded = trustPolicy.takeRecorded(forTask: taskIdentifier) {
            return .untrustedCertificate(recorded.details, changed: recorded.changed)
        }
        return TransportErrors.map(error)
    }

    /// The elapsed milliseconds since a monotonic start time.
    private func elapsedMilliseconds(since started: UInt64) -> Int {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= started else { return 0 }
        return Int((now - started) / 1_000_000)
    }

    /// Completes a data task from its final state and error.
    private func completeDataTask(
        _ state: DataTaskState,
        identifier: Int,
        error: (any Error)?
    ) {
        let elapsed = elapsedMilliseconds(since: state.started)
        if let error {
            let mapped = mapTransportError(error, taskIdentifier: identifier)
            logRequest(state.request, status: nil, elapsedMilliseconds: elapsed)
            if state.limitExceeded {
                state.continuation?.resume(throwing: HSError.invalid(detail: "The response is too large."))
            } else {
                state.continuation?.resume(throwing: mapped)
            }
            return
        }
        if state.limitExceeded {
            logRequest(state.request, status: state.response?.statusCode, elapsedMilliseconds: elapsed)
            state.continuation?.resume(throwing: HSError.invalid(detail: "The response is too large."))
            return
        }
        guard let response = state.response else {
            logRequest(state.request, status: nil, elapsedMilliseconds: elapsed)
            state.continuation?.resume(throwing: HSError.decoding)
            return
        }
        logRequest(state.request, status: response.statusCode, elapsedMilliseconds: elapsed)
        state.continuation?.resume(returning: (state.buffer, response))
    }

    /// Completes a stream task from its final state and error.
    private func completeStreamTask(
        _ state: StreamTaskState,
        identifier: Int,
        error: (any Error)?
    ) {
        let elapsed = elapsedMilliseconds(since: state.started)
        lock.lock()
        let responseContinuation = state.responseContinuation
        state.responseContinuation = nil
        lock.unlock()

        if let error {
            let mapped = mapTransportError(error, taskIdentifier: identifier)
            logRequest(state.request, status: nil, elapsedMilliseconds: elapsed)
            responseContinuation?.resume(throwing: mapped)
            state.continuation.finish(throwing: mapped)
        } else {
            logRequest(state.request, status: state.statusCode, elapsedMilliseconds: elapsed)
            if let responseContinuation {
                responseContinuation.resume(throwing: HSError.decoding)
            }
            state.continuation.finish()
        }
    }

    /// Compares two URLs by scheme, host and effective port.
    static func sameOrigin(_ first: URL, _ second: URL) -> Bool {
        guard let firstScheme = first.scheme?.lowercased(),
              let secondScheme = second.scheme?.lowercased(),
              firstScheme == secondScheme,
              let firstHost = first.host?.lowercased(),
              let secondHost = second.host?.lowercased(),
              firstHost == secondHost
        else { return false }
        return effectivePort(first) == effectivePort(second)
    }

    /// The explicit port, or the scheme's default port.
    private static func effectivePort(_ url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "http": return 80
        case "https": return 443
        default: return nil
        }
    }
}

extension HTTPClient: URLSessionDataDelegate {
    /// Receives the response headers for a data or stream task.
    package func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let identifier = dataTask.taskIdentifier
        guard let httpResponse = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        lock.lock()
        let dataState = dataStates[identifier]
        let streamState = streamStates[identifier]
        if let dataState {
            dataState.response = httpResponse
        }
        var responseContinuation: CheckedContinuation<HTTPURLResponse, any Error>?
        if let streamState {
            streamState.statusCode = httpResponse.statusCode
            responseContinuation = streamState.responseContinuation
            streamState.responseContinuation = nil
        }
        lock.unlock()

        if dataState != nil || streamState != nil {
            completionHandler(.allow)
        } else {
            completionHandler(.cancel)
            return
        }
        responseContinuation?.resume(returning: httpResponse)
    }

    /// Receives one body chunk for a data or stream task.
    package func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        let identifier = dataTask.taskIdentifier
        lock.lock()
        let dataState = dataStates[identifier]
        let streamState = streamStates[identifier]
        lock.unlock()

        if let dataState {
            dataState.buffer.append(data)
            if dataState.buffer.count > dataState.limit && !dataState.limitExceeded {
                dataState.limitExceeded = true
                dataTask.cancel()
            }
        } else if let streamState {
            streamState.continuation.yield(data)
        }
    }

    /// Completes a task, mapping any error to an `HSError`.
    package func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        let identifier = task.taskIdentifier
        lock.lock()
        let dataState = dataStates.removeValue(forKey: identifier)
        let streamState = streamStates.removeValue(forKey: identifier)
        lock.unlock()

        if let dataState {
            completeDataTask(dataState, identifier: identifier, error: error)
        } else if let streamState {
            completeStreamTask(streamState, identifier: identifier, error: error)
        }
    }

    /// Answers a server trust challenge with the pinned key or the system trust store.
    package func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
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
            taskIdentifier: task.taskIdentifier
        )
        completionHandler(result.0, result.1)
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
        if let origin, let destination = request.url, Self.sameOrigin(origin, destination) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

/// Maps URL loading errors to the app's error type without keeping the URL.
enum TransportErrors {
    /// Maps a transport error to an `HSError`.
    ///
    /// - Parameter error: The error from a URL loading task.
    /// - Returns: `.offline` without a connection, `.cancelled` when cancelled, else `.unreachable`.
    static func map(_ error: any Error) -> HSError {
        let code: URLError.Code?
        if let urlError = error as? URLError {
            code = urlError.code
        } else {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain {
                code = URLError.Code(rawValue: nsError.code)
            } else {
                code = nil
            }
        }
        switch code {
        case .some(.notConnectedToInternet), .some(.dataNotAllowed):
            return .offline
        case .some(.cancelled):
            return .cancelled
        default:
            return .unreachable
        }
    }
}

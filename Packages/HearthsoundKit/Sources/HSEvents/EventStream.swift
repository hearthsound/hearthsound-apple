// SPDX-License-Identifier: MPL-2.0
// EventStream: the SSE connection with resume, watchdog, backoff and wake.
import Foundation
import HSModel
import HSTransport

/// A signal from the event stream.
package enum EventSignal: Sendable, Equatable {
    /// The stream connected and the server accepted the request.
    case connected
    /// The stream lost its connection.
    case disconnected
    /// A server event arrived.
    case event(ServerEvent)
    /// Events were missed, so the client should refetch its state. When a new connection is the reason, this comes
    /// just before its `connected`.
    case resync
    /// The server rejected the credential; the stream stays stopped.
    case unauthorized
}

/// A broadcast wake channel that resumes every waiter on a signal.
private final class WakeChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextID = 0
    private var pending = false

    /// Resumes every waiter, or records the signal for the next waiter.
    func signal() {
        lock.lock()
        if waiters.isEmpty {
            pending = true
            lock.unlock()
            return
        }
        let current = waiters
        waiters.removeAll()
        lock.unlock()
        for (_, continuation) in current {
            continuation.resume()
        }
    }

    /// Clears a pending signal, used when a fresh run starts.
    func reset() {
        lock.lock()
        pending = false
        lock.unlock()
    }

    /// Registers a waiter, or returns nil when a signal is already pending or
    /// the task is cancelled.
    private func beginWait() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        if pending {
            pending = false
            return nil
        }
        if Task.isCancelled {
            return nil
        }
        let id = nextID
        nextID += 1
        return id
    }

    /// Suspends until `signal()` is called or the task is cancelled.
    func wait() async {
        guard let id = beginWait() else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if pending || Task.isCancelled {
                    pending = false
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters[id] = continuation
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let waiter = waiters.removeValue(forKey: id)
            lock.unlock()
            waiter?.resume()
        }
    }
}

/// The server-sent-events connection, with resume, a silence watchdog,
/// exponential backoff and an immediate wake.
///
/// `signals()` returns one consumer's stream. Call `start()` to connect;
/// `stop()` ends the connection and keeps the last event id for the next
/// start. A 401 answer yields `unauthorized` and leaves the stream stopped.
///
/// `URLSession` reports a response only with its first data, and a quiet server
/// sends nothing for 15 seconds. So every request asks for something the server
/// answers at once: an impossible event id brings the `events-lost` notice, and
/// the id before the last one brings the last event again. That first frame
/// carries no news and is skipped.
package actor EventStream {
    /// How long a connection may receive no byte before the watchdog drops it.
    private static let watchdogTimeout: TimeInterval = 40
    /// The reconnect delays in seconds, indexed by the failed attempt count.
    private static let reconnectDelays: [TimeInterval] = [1, 2, 4, 8, 15, 30]

    private enum RunOutcome {
        case reconnect
        case unauthorized
    }

    private nonisolated let connection: ServerConnection
    private nonisolated let http: HTTPClient
    private nonisolated let clock: any HSTiming
    private nonisolated let jitter: @Sendable () -> Double
    private nonisolated let log: HSLog
    private nonisolated let wakeChannel = WakeChannel()

    private var signalContinuation: AsyncStream<EventSignal>.Continuation?
    private var runTask: Task<Void, Never>?
    private var runID = 0
    private var running = false
    private var lastEventID: String?
    private var currentStream: HTTPStream?
    private var watchdogTask: Task<Void, Never>?
    private var connectionToken = 0

    /// Creates an event stream.
    ///
    /// - Parameters:
    ///   - connection: The server address, API key and client name.
    ///   - http: The HTTP client for the event request.
    ///   - clock: The clock driving the silence watchdog and reconnect delays.
    ///   - jitter: A random multiplier in 0.5 through 1 applied to each delay.
    ///   - log: The log for dropped frames and connection failures.
    package init(
        connection: ServerConnection,
        http: HTTPClient,
        clock: any HSTiming,
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.5...1.0) },
        log: HSLog = .live
    ) {
        self.connection = connection
        self.http = http
        self.clock = clock
        self.jitter = jitter
        self.log = log
    }

    /// Returns the one consumer's signal stream.
    ///
    /// Calling this again finishes the previous stream.
    package func signals() -> AsyncStream<EventSignal> {
        let (stream, continuation) = AsyncStream<EventSignal>.makeStream()
        signalContinuation?.finish()
        signalContinuation = continuation
        return stream
    }

    /// Finishes the signal stream, ending its consumer.
    package func finishSignals() {
        signalContinuation?.finish()
        signalContinuation = nil
    }

    /// Starts connecting and reconnecting until `stop()` or an unauthorized answer.
    package func start() {
        guard runTask == nil else { return }
        running = true
        wakeChannel.reset()
        runID += 1
        let id = runID
        runTask = Task { [weak self] in
            await self?.run(id: id)
        }
    }

    /// Stops the connection, keeping the last event id for the next start.
    package func stop() {
        running = false
        runID += 1
        watchdogTask?.cancel()
        watchdogTask = nil
        currentStream?.cancel()
        currentStream = nil
        wakeChannel.signal()
        runTask?.cancel()
        runTask = nil
    }

    /// Ends a reconnect wait at once and connects again.
    package func wake() {
        wakeChannel.signal()
    }

    /// Runs the connect, read and reconnect loop.
    private func run(id: Int) async {
        var attempt = 0

        while running && !Task.isCancelled && id == runID {
            connectionToken += 1
            let token = connectionToken
            var parser = SSEParser()
            var outcome = RunOutcome.reconnect
            let resumeID = lastEventID
            var isFirstFrame = true

            do {
                var request = connection.native("/events")
                request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                request.setValue(Self.requestedID(after: resumeID), forHTTPHeaderField: "Last-Event-ID")
                let stream = try await http.stream(for: request)
                guard running, !Task.isCancelled, id == runID else {
                    stream.cancel()
                    break
                }
                currentStream = stream
                if stream.response.statusCode == 401 {
                    stream.cancel()
                    currentStream = nil
                    outcome = .unauthorized
                } else if (200..<300).contains(stream.response.statusCode) {
                    armWatchdog(token: token)
                    if resumeID == nil {
                        yieldSignal(.resync)
                    }
                    yieldSignal(.connected)
                    for try await chunk in stream.chunks {
                        guard running, !Task.isCancelled, id == runID else { break }
                        if chunk.isEmpty { continue }
                        attempt = 0
                        armWatchdog(token: token)
                        for frame in parser.feed(chunk) {
                            if !(isFirstFrame && isOpening(frame, after: resumeID)) {
                                process(frame: frame)
                            }
                            isFirstFrame = false
                        }
                    }
                    outcome = .reconnect
                } else {
                    stream.cancel()
                    outcome = .reconnect
                }
            } catch let error as HSError {
                log.debug("event stream error \(error)")
                outcome = .reconnect
            } catch {
                log.debug("event stream error")
                outcome = .reconnect
            }

            if !running || Task.isCancelled || id != runID {
                break
            }

            watchdogTask?.cancel()
            watchdogTask = nil
            currentStream = nil

            if case .unauthorized = outcome {
                running = false
                yieldSignal(.unauthorized)
                break
            }
            yieldSignal(.disconnected)

            let index = min(attempt, Self.reconnectDelays.count - 1)
            let base = Self.reconnectDelays[index]
            attempt += 1
            let factor = min(max(jitter(), 0.5), 1.0)
            await waitBeforeReconnect(delay: base * factor)
        }

        finishRun(id: id)
    }

    /// The `Last-Event-ID` that makes the server send a frame at once.
    ///
    /// - Parameter resumeID: The id of the last event received, when there is one.
    /// - Returns: The id before it, or one no server ever reaches.
    private static func requestedID(after resumeID: String?) -> String {
        guard let last = resumeID.flatMap({ UInt64($0) }) else { return String(UInt64.max) }
        return String(last > 0 ? last - 1 : 0)
    }

    /// Whether a connection's first frame is the one `requestedID(after:)` asked for.
    private func isOpening(_ frame: SSEFrame, after resumeID: String?) -> Bool {
        if let resumeID { return frame.id == resumeID }
        if case .notice(_, _, "events-lost") = ServerEvent.decode(frame: frame) { return true }
        return false
    }

    /// Processes one SSE frame, updating the resume id first.
    private func process(frame: SSEFrame) {
        if let id = frame.id, UInt64(id) != nil {
            lastEventID = id
        }
        guard let event = ServerEvent.decode(frame: frame) else {
            log.debug("dropping undecodable event of type \(frame.event ?? "unknown")")
            return
        }
        yieldSignal(.event(event))
        if case .notice(_, _, let code) = event, code == "events-lost" {
            yieldSignal(.resync)
        }
    }

    /// Suspends for the reconnect delay or until `wake()` is called.
    private func waitBeforeReconnect(delay: TimeInterval) async {
        if Task.isCancelled { return }
        let clock = self.clock
        let wake = self.wakeChannel
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                try? await clock.sleep(for: delay)
            }
            group.addTask {
                await wake.wait()
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// Arms the silence watchdog for the current connection.
    private func armWatchdog(token: Int) {
        watchdogTask?.cancel()
        let clock = self.clock
        watchdogTask = Task { [weak self] in
            do {
                try await clock.sleep(for: Self.watchdogTimeout)
            } catch {
                return
            }
            await self?.watchdogFired(token: token)
        }
    }

    /// Cancels the connection when the watchdog timed out.
    private func watchdogFired(token: Int) {
        guard running, token == connectionToken, let stream = currentStream else { return }
        stream.cancel()
    }

    /// Clears the run reference when this run is still the current one.
    private func finishRun(id: Int) {
        guard id == runID else { return }
        watchdogTask?.cancel()
        watchdogTask = nil
        currentStream = nil
        runTask = nil
    }

    /// Yields one signal to the consumer, when there is one.
    private func yieldSignal(_ signal: EventSignal) {
        signalContinuation?.yield(signal)
    }
}

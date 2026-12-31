// SPDX-License-Identifier: MPL-2.0
// EventStreamTests: resume, events-lost resync, undecodable frames, unauthorized,
// the silence watchdog, reconnect backoff and wake against a stub server.
import Foundation
import HSEvents
import HSModel
import HSTestSupport
import HSTransport
import Testing

/// A thread-safe list of observed signals.
private final class SignalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [EventSignal] = []

    /// Appends one signal.
    func append(_ signal: EventSignal) {
        lock.lock()
        items.append(signal)
        lock.unlock()
    }

    /// A snapshot of the signals so far.
    var all: [EventSignal] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// A thread-safe list of log lines.
private final class LogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    /// Appends one line.
    func append(_ message: String) {
        lock.lock()
        items.append(message)
        lock.unlock()
    }

    /// A snapshot of the lines so far.
    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// A thread-safe counter.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    /// Increments and returns the new value.
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

/// A quiet log.
private func quietLog() -> HSLog {
    HSLog { _, _ in }
}

/// One SSE frame's bytes.
private func sseFrame(id: String? = nil, event: String, data: String) -> Data {
    var text = ""
    if let id {
        text += "id: \(id)\n"
    }
    text += "event: \(event)\n"
    for line in data.split(separator: "\n", omittingEmptySubsequences: false) {
        text += "data: \(line)\n"
    }
    text += "\n"
    return Data(text.utf8)
}

/// Polls a condition with a real-time timeout.
private func poll(
    timeout: TimeInterval = 20,
    until condition: @escaping @Sendable () -> Bool
) async {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(timeout))
    while clock.now < deadline {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// Waits until the manual clock has a sleeper due after `delta` seconds.
private func waitForDeadline(
    _ clock: ManualClock,
    after delta: TimeInterval,
    timeout: TimeInterval = 20
) async {
    await poll(timeout: timeout) {
        let now = clock.currentSeconds
        return clock.pendingDeadlineSeconds.contains { abs($0 - (now + delta)) < 0.005 }
    }
}

/// A running event stream with its client and signal collector.
private final class Harness: @unchecked Sendable {
    let server: StubServer
    let client: HTTPClient
    let clock = ManualClock()
    let stream: EventStream
    let signals = SignalLog()
    private var consumer: Task<Void, Never>?

    /// Creates a harness and starts consuming signals.
    init(
        jitter: @escaping @Sendable () -> Double = { 1 },
        log: HSLog = quietLog(),
        handler: @escaping @Sendable (StubRequest) -> StubResponse
    ) {
        let server = StubServer(handler: handler)
        let client = HTTPClient(log: quietLog())
        self.server = server
        self.client = client
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        self.stream = EventStream(
            connection: connection,
            http: client,
            clock: clock,
            jitter: jitter,
            log: log
        )
    }

    /// Creates the signal consumer and starts the stream.
    func start() async {
        let streamSignals = await stream.signals()
        let collector = signals
        consumer = Task {
            for await signal in streamSignals {
                collector.append(signal)
            }
        }
        await stream.start()
    }

    /// Stops the stream and releases the client and server.
    func shutdown() async {
        await stream.stop()
        consumer?.cancel()
        client.invalidate()
        server.stop()
    }
}

@Suite("HSEventStream")
struct EventStreamTests {
    /// Checks the first connection gets a resync, the frame arrives, and the
    /// reconnect sends `Last-Event-ID` and stops on 401.
    @Test func resumeHeaderAndResync() async throws {
        let counter = Counter()
        let frame = sseFrame(
            id: "7",
            event: "track.availability",
            data: #"{"id":7,"at":1,"type":"track.availability","data":{"trackId":"tr_1","availability":"local"}}"#
        )
        let harness = Harness { _ in
            if counter.next() == 1 {
                return StubResponse.data(frame, status: 200, headers: ["Content-Type": "text/event-stream"])
            }
            return StubResponse.data(Data(), status: 401, headers: ["Content-Type": "application/problem+json"])
        }
        await harness.start()
        let log = harness.signals
        let clock = harness.clock

        await poll { log.all.contains(.event(.trackAvailability(songID: "tr_1", availability: .local))) }
        await poll { log.all.contains(.disconnected) }
        #expect(log.all.contains(.connected))
        #expect(log.all.filter { $0 == .resync }.count == 1)

        await waitForDeadline(clock, after: 1)
        clock.advance(by: .seconds(1.01))
        await poll { log.all.contains(.unauthorized) }

        #expect(harness.server.requests.count == 2)
        let first = harness.server.requests[0]
        #expect(first.method == "GET")
        #expect(first.path == "/api/v1/events")
        #expect(first.header("authorization") == "Bearer k")
        #expect(first.header("accept") == "text/event-stream")
        #expect(first.header("last-event-id") == "18446744073709551615")
        let second = harness.server.requests[1]
        #expect(second.header("last-event-id") == "6")

        clock.advance(by: .seconds(120))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(harness.server.requests.count == 2)
        #expect(log.all.filter { $0 == .resync }.count == 1)

        await harness.shutdown()
    }

    /// Checks `events-lost` yields a resync and does not move the last id.
    @Test func eventsLostResyncsWithoutMovingID() async throws {
        let counter = Counter()
        let firstFrame = sseFrame(
            id: "3",
            event: "track.availability",
            data: #"{"id":3,"at":1,"type":"track.availability","data":{"trackId":"tr_2","availability":"remote"}}"#
        )
        let lostFrame = sseFrame(
            event: "system.notice",
            data: #"{"at":2,"type":"system.notice","data":{"level":"warn","message":"Events were lost.","code":"events-lost"}}"#
        )
        let body = firstFrame + lostFrame
        let harness = Harness { _ in
            if counter.next() == 1 {
                return StubResponse.data(body, status: 200, headers: ["Content-Type": "text/event-stream"])
            }
            return StubResponse.data(Data(), status: 401)
        }
        await harness.start()
        let log = harness.signals
        let clock = harness.clock

        await poll { log.all.contains(.event(.notice(level: "warn", message: "Events were lost.", code: "events-lost"))) }
        await poll { log.all.contains(.disconnected) }
        // One resync on the first connection without an id, one for events-lost.
        #expect(log.all.filter { $0 == .resync }.count == 2)

        await waitForDeadline(clock, after: 1)
        clock.advance(by: .seconds(1.01))
        await poll { log.all.contains(.unauthorized) }
        #expect(harness.server.requests.count == 2)
        #expect(harness.server.requests[1].header("last-event-id") == "2")

        await harness.shutdown()
    }

    /// Checks an undecodable frame is dropped, logged by type, and still moves
    /// the last id.
    @Test func undecodableFrameAdvancesLastID() async throws {
        let capture = LogCapture()
        let log = HSLog { _, message in capture.append(message) }
        let counter = Counter()
        let badFrame = sseFrame(id: "9", event: "acquisition.updated", data: "not json at all")
        let harness = Harness(log: log) { _ in
            if counter.next() == 1 {
                return StubResponse.data(badFrame, status: 200, headers: ["Content-Type": "text/event-stream"])
            }
            return StubResponse.data(Data(), status: 401)
        }
        await harness.start()
        let signals = harness.signals
        let clock = harness.clock

        await poll { signals.all.contains(.disconnected) }
        #expect(!signals.all.contains { if case .event = $0 { return true } else { return false } })
        #expect(capture.all.contains { $0.contains("acquisition.updated") })

        await waitForDeadline(clock, after: 1)
        clock.advance(by: .seconds(1.01))
        await poll { signals.all.contains(.unauthorized) }
        #expect(harness.server.requests.count == 2)
        #expect(harness.server.requests[1].header("last-event-id") == "8")

        await harness.shutdown()
    }

    /// Checks the frames the server sends at once are not taken for news: the
    /// lost notice on a first connection, and the last event on a reconnect.
    @Test func openingFramesAreSkipped() async throws {
        func availability(_ id: Int) -> Data {
            sseFrame(
                id: "\(id)",
                event: "track.availability",
                data: #"{"id":\#(id),"at":1,"type":"track.availability","data":{"trackId":"tr_\#(id)","availability":"local"}}"#
            )
        }
        let lost = sseFrame(
            event: "system.notice",
            data: #"{"at":2,"type":"system.notice","data":{"level":"warn","message":"Events were lost.","code":"events-lost"}}"#
        )
        let counter = Counter()
        let bodies = [lost + availability(7), availability(7) + availability(8), lost]
        let harness = Harness { _ in
            let call = counter.next()
            guard call <= bodies.count else { return StubResponse.data(Data(), status: 401) }
            return StubResponse.data(bodies[call - 1], status: 200, headers: ["Content-Type": "text/event-stream"])
        }
        await harness.start()
        let log = harness.signals
        for connection in 1...bodies.count {
            await poll { log.all.filter { $0 == .disconnected }.count == connection }
            await waitForDeadline(harness.clock, after: 1)
            harness.clock.advance(by: .seconds(1.01))
        }
        await poll { log.all.contains(.unauthorized) }

        #expect(harness.server.requests.map { $0.header("last-event-id") } == ["18446744073709551615", "6", "7", "7"])
        #expect(log.all == [
            .resync, .connected, .event(.trackAvailability(songID: "tr_7", availability: .local)), .disconnected,
            .connected, .event(.trackAvailability(songID: "tr_8", availability: .local)), .disconnected,
            // Lost events on a reconnect are news.
            .connected, .event(.notice(level: "warn", message: "Events were lost.", code: "events-lost")), .resync, .disconnected,
            .unauthorized,
        ])
        await harness.shutdown()
    }

    /// Checks a 401 yields unauthorized once and stays stopped.
    @Test func unauthorizedStops() async throws {
        let harness = Harness { _ in
            StubResponse.data(Data(), status: 401, headers: ["Content-Type": "application/problem+json"])
        }
        await harness.start()
        let log = harness.signals

        await poll { log.all.contains(.unauthorized) }
        harness.clock.advance(by: .seconds(120))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(harness.server.requests.count == 1)
        #expect(log.all == [.unauthorized])

        await harness.shutdown()
    }

    /// Checks the 40 s silence watchdog drops the connection and reconnects.
    @Test func watchdogDropsSilentConnection() async throws {
        let counter = Counter()
        let harness = Harness { _ in
            if counter.next() == 1 {
                return StubResponse(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: .chunks([
                        .init(Data(": open\n\n".utf8), delay: .zero),
                        .init(Data(": late\n\n".utf8), delay: .seconds(30)),
                    ])
                )
            }
            return StubResponse.data(Data(), status: 401)
        }
        await harness.start()
        let log = harness.signals
        let clock = harness.clock

        await poll { log.all.contains(.connected) }
        await waitForDeadline(clock, after: 40)
        clock.advance(by: .seconds(40))
        await poll { log.all.contains(.disconnected) }

        await waitForDeadline(clock, after: 1)
        clock.advance(by: .seconds(1.01))
        await poll { log.all.contains(.unauthorized) }
        #expect(harness.server.requests.count == 2)

        await harness.shutdown()
    }

    /// Checks the reconnect delays run 1, 2, 4, 8, 15, 30, 30 seconds when the
    /// server closes without sending a byte.
    @Test func backoffSequence() async throws {
        let harness = Harness { _ in
            StubResponse.data(Data(), status: 200, headers: ["Content-Type": "text/event-stream"])
        }
        await harness.start()
        let log = harness.signals
        let clock = harness.clock
        let bases: [TimeInterval] = [1, 2, 4, 8, 15, 30, 30]

        await poll { harness.server.requests.count == 1 }
        for (index, base) in bases.enumerated() {
            await poll { log.all.filter { $0 == .disconnected }.count == index + 1 }
            await waitForDeadline(clock, after: base)
            clock.advance(by: .seconds(base - 0.02))
            try? await Task.sleep(for: .milliseconds(30))
            #expect(harness.server.requests.count == index + 1, "early reconnect before \(base) s")
            clock.advance(by: .seconds(0.04))
            await poll { harness.server.requests.count == index + 2 }
        }
        #expect(harness.server.requests.count == bases.count + 1)

        await harness.shutdown()
    }

    /// Checks each delay is multiplied by the jitter factor.
    @Test func jitterMultipliesDelay() async throws {
        let counter = Counter()
        let harness = Harness(jitter: { 0.5 }) { _ in
            if counter.next() == 1 {
                return StubResponse.data(Data(), status: 200, headers: ["Content-Type": "text/event-stream"])
            }
            return StubResponse.data(Data(), status: 401)
        }
        await harness.start()
        let log = harness.signals
        let clock = harness.clock

        await poll { log.all.contains(.disconnected) }
        await waitForDeadline(clock, after: 0.5)
        clock.advance(by: .seconds(0.4))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(harness.server.requests.count == 1)
        clock.advance(by: .seconds(0.15))
        await poll { harness.server.requests.count == 2 }
        await poll { log.all.contains(.unauthorized) }

        await harness.shutdown()
    }

    /// Checks the backoff resets after the first received byte.
    @Test func backoffResetsAfterFirstByte() async throws {
        let counter = Counter()
        let harness = Harness { _ in
            switch counter.next() {
            case 1:
                return StubResponse.data(Data(), status: 200, headers: ["Content-Type": "text/event-stream"])
            case 2:
                return StubResponse.data(Data(": keepalive\n\n".utf8), status: 200, headers: ["Content-Type": "text/event-stream"])
            default:
                return StubResponse.data(Data(), status: 401)
            }
        }
        await harness.start()
        let log = harness.signals
        let clock = harness.clock

        // First connection fails before any byte: delay 1 s.
        await poll { log.all.filter { $0 == .disconnected }.count == 1 }
        await waitForDeadline(clock, after: 1)
        clock.advance(by: .seconds(1.01))
        await poll { harness.server.requests.count == 2 }

        // Second connection received a byte, so the next delay is 1 s, not 2 s.
        await poll { log.all.filter { $0 == .disconnected }.count == 2 }
        await waitForDeadline(clock, after: 1)
        clock.advance(by: .seconds(1.01))
        await poll { log.all.contains(.unauthorized) }
        #expect(harness.server.requests.count == 3)

        await harness.shutdown()
    }

    /// Checks `wake()` ends the reconnect wait at once without advancing the clock.
    @Test func wakeEndsWaitImmediately() async throws {
        let counter = Counter()
        let harness = Harness { _ in
            if counter.next() == 1 {
                return StubResponse.data(Data(), status: 200, headers: ["Content-Type": "text/event-stream"])
            }
            return StubResponse.data(Data(), status: 401)
        }
        await harness.start()
        let log = harness.signals
        let clock = harness.clock

        await poll { log.all.contains(.disconnected) }
        await waitForDeadline(clock, after: 1)
        await harness.stream.wake()
        await poll { harness.server.requests.count == 2 }
        // The clock never moved.
        #expect(clock.currentSeconds == 0)
        await poll { log.all.contains(.unauthorized) }

        await harness.shutdown()
    }
}

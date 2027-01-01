// SPDX-License-Identifier: MPL-2.0
// ServicesModelTests: the services list, the debounced schedule, its refusals and the late answers.
import Foundation
import HSModel
import HSNativeAPI
import HSScreens
import HSTestSupport
import HSTransport
import Testing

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

/// One service answer: the fixture service with its schedule.
///
/// - Parameters:
///   - frequency: The schedule's frequency.
///   - time: The schedule's time, or nil for an hourly schedule.
///   - precision: `hour` or `minute`.
/// - Returns: The JSON text of the service.
private func serviceJSON(
    frequency: String = "daily",
    time: String? = "04:00",
    precision: String = "hour"
) -> String {
    let timeText = time.map { "\"\($0)\"" } ?? "null"
    return """
    {"slug":"fixdisc","displayName":"Scrobble fixture",\
    "pluginId":"com.example.scrobble-fixture","layers":["discovery","scrobble"],\
    "linkMethod":"config","userConfig":{"schema":{"type":"object",\
    "properties":{"token":{"type":"string","writeOnly":true,"title":"Token"}},\
    "required":["token"]},"uiSchema":{"type":"VerticalLayout",\
    "elements":[{"type":"Control","scope":"#/properties/token"}]}},\
    "linked":true,"accountName":"fixture-user","config":{"token":"[sealed]"},\
    "pendingScrobbles":0,"failedScrobbles":0,"playlistSchedule":{"frequency":"\(frequency)",\
    "time":\(timeText),"allowedFrequencies":["hourly","daily","weekly","monthly","yearly"],\
    "timePrecision":"\(precision)"}}
    """
}

/// The providers answer with the fixture service and its schedule.
///
/// - Parameters:
///   - frequency: The schedule's frequency.
///   - time: The schedule's time, or nil for an hourly schedule.
///   - precision: `hour` or `minute`.
/// - Returns: The JSON text.
private func providerJSON(
    frequency: String = "daily",
    time: String? = "04:00",
    precision: String = "hour"
) -> String {
    "{\"providers\":[\(serviceJSON(frequency: frequency, time: time, precision: precision))]}"
}

/// Lets a waiting task of the model register its clock sleep before the clock moves.
private func settle() async {
    try? await Task.sleep(for: .milliseconds(30))
}

/// An answer with the given JSON text.
///
/// - Parameters:
///   - text: The JSON body.
///   - status: The status code.
/// - Returns: The stub answer.
private func answer(_ text: String, status: Int = 200) -> StubResponse {
    StubResponse.data(
        Data(text.utf8),
        status: status,
        headers: ["Content-Type": status == 200 ? "application/json" : "application/problem+json"]
    )
}

@Suite("Services Model")
@MainActor
struct ServicesModelTests {

    /// Builds the model over a stub server and a manual clock.
    private func makeModel(server: StubServer, client: HTTPClient, clock: ManualClock) -> ServicesModel {
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        return ServicesModel(
            native: NativeAPI(connection: connection, http: client),
            clock: ManualClockTiming(clock)
        )
    }

    /// Loading reads the service and its schedule.
    @Test func loadReadsTheSchedule() async throws {
        let server = StubServer { _ in
            answer(providerJSON())
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let model = makeModel(server: server, client: client, clock: ManualClock())

        await model.load()
        #expect(model.phase == .loaded)
        let service = try #require(model.services.first)
        #expect(service.slug == "fixdisc")
        #expect(service.isLinked)
        let schedule = try #require(service.schedule)
        #expect(schedule.frequency == .daily)
        #expect(schedule.hour == 4)
        #expect(schedule.minute == 0)
        #expect(!schedule.picksMinute)
        #expect(model.loadFailure == nil)
    }

    /// Several quick schedule changes show at once and send one request after the delay.
    @Test func quickScheduleChangesSendOneRequest() async throws {
        let server = StubServer { request in
            if request.method == "GET" {
                return answer(providerJSON())
            }
            return answer(serviceJSON(frequency: "weekly", time: "06:00"))
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let clock = ManualClock()
        let model = makeModel(server: server, client: client, clock: clock)
        await model.load()

        model.setSchedule(slug: "fixdisc", frequency: .daily, hour: 7, minute: 0)
        model.setSchedule(slug: "fixdisc", frequency: .weekly, hour: 6, minute: 0)
        #expect(model.services.first?.schedule?.frequency == .weekly, "the change did not show at once")
        #expect(model.services.first?.schedule?.hour == 6)
        await settle()
        #expect(!server.requests.contains { $0.method == "PUT" }, "the schedule was sent before the delay")

        clock.advance(by: .seconds(0.6))
        await poll { server.requests.contains { $0.method == "PUT" } }
        try? await Task.sleep(for: .milliseconds(150))
        let puts = server.requests.filter { $0.method == "PUT" }
        #expect(puts.count == 1, "the quick changes sent \(puts.count) requests")
        let body = try #require(puts.first?.bodyString)
        #expect(body.contains("\"weekly\""))
        #expect(body.contains("06:00"))
        #expect(model.services.first?.schedule?.hour == 6)
    }

    /// A refused schedule goes back to the confirmed one and records the reason.
    @Test func refusedScheduleGoesBack() async throws {
        let server = StubServer { request in
            if request.method == "GET" {
                return answer(providerJSON())
            }
            return answer(
                #"{"type":"https://hearthsound.app/problems/frequency-not-allowed","title":"Not allowed","status":422,"code":"frequency-not-allowed","detail":"The frequency cannot be used."}"#,
                status: 422
            )
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let clock = ManualClock()
        let model = makeModel(server: server, client: client, clock: clock)
        await model.load()

        model.setSchedule(slug: "fixdisc", frequency: .daily, hour: 7, minute: 0)
        #expect(model.services.first?.schedule?.hour == 7)
        await settle()
        clock.advance(by: .seconds(0.6))
        await poll { model.scheduleFailure(slug: "fixdisc") != nil }
        #expect(model.scheduleFailure(slug: "fixdisc") == .invalid(detail: "The frequency cannot be used."))
        #expect(model.services.first?.schedule?.hour == 4, "the refused schedule stayed on screen")
        #expect(model.services.first?.schedule?.frequency == .daily)
    }

    /// A late answer of an older schedule change does not replace a newer one.
    @Test func lateScheduleAnswerLoses() async throws {
        let releaseFirst = Locked(false)
        let server = StubServer { request in
            if request.method == "GET" {
                return answer(providerJSON())
            }
            let body = request.bodyString ?? ""
            if body.contains("07:00") {
                while !releaseFirst.get() {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                return answer(serviceJSON(frequency: "daily", time: "07:00"))
            }
            return answer(serviceJSON(frequency: "weekly", time: "06:00"))
        }
        defer {
            releaseFirst.set(true)
            server.stop()
        }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let clock = ManualClock()
        let model = makeModel(server: server, client: client, clock: clock)
        await model.load()

        model.setSchedule(slug: "fixdisc", frequency: .daily, hour: 7, minute: 0)
        await settle()
        clock.advance(by: .seconds(0.6))
        await poll { server.requests.contains { $0.method == "PUT" } }

        model.setSchedule(slug: "fixdisc", frequency: .weekly, hour: 6, minute: 0)
        await settle()
        clock.advance(by: .seconds(0.6))
        await poll { server.requests.filter { $0.method == "PUT" }.count == 2 }
        releaseFirst.set(true)
        try? await Task.sleep(for: .milliseconds(200))
        let schedule = try #require(model.services.first?.schedule)
        #expect(schedule.frequency == .weekly)
        #expect(schedule.hour == 6)
        #expect(model.scheduleFailure(slug: "fixdisc") == nil)
    }

    /// The answer to Save replaces the service but keeps a schedule changed while it was on its way.
    @Test func lateSaveAnswerKeepsNewerSchedule() async throws {
        let releaseSave = Locked(false)
        let server = StubServer { request in
            if request.method == "GET" {
                return answer(providerJSON())
            }
            if request.path.hasSuffix("/playlist-schedule") {
                return answer(serviceJSON(frequency: "weekly", time: "06:00"))
            }
            while !releaseSave.get() {
                Thread.sleep(forTimeInterval: 0.01)
            }
            return answer(serviceJSON())
        }
        defer {
            releaseSave.set(true)
            server.stop()
        }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let clock = ManualClock()
        let model = makeModel(server: server, client: client, clock: clock)
        await model.load()

        let saving = Task { await model.save(slug: "fixdisc", config: ["token": .string("good")]) }
        await poll { server.requests.contains { $0.method == "PUT" && $0.path.hasSuffix("/config") } }
        model.setSchedule(slug: "fixdisc", frequency: .weekly, hour: 6, minute: 0)
        releaseSave.set(true)
        let result = await saving.value
        guard case .success = result else {
            Issue.record("saving a configuration failed")
            return
        }
        let schedule = try #require(model.services.first?.schedule)
        #expect(schedule.frequency == .weekly, "the save answer replaced the newer schedule")
        #expect(schedule.hour == 6)
    }

    /// A save answered while a schedule waits keeps the chosen schedule, which then goes out.
    @Test func saveWhileAScheduleWaitsKeepsTheChosenSchedule() async throws {
        let server = StubServer { request in
            if request.method == "GET" {
                return answer(providerJSON())
            }
            if request.path.hasSuffix("/playlist-schedule") {
                return answer(serviceJSON(frequency: "weekly", time: "06:00"))
            }
            return answer(serviceJSON(frequency: "daily", time: "04:00"))
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let clock = ManualClock()
        let model = makeModel(server: server, client: client, clock: clock)
        await model.load()

        model.setSchedule(slug: "fixdisc", frequency: .weekly, hour: 6, minute: 0)
        let result = await model.save(slug: "fixdisc", config: ["token": .string("good")])
        guard case .success = result else {
            Issue.record("saving a configuration failed")
            return
        }
        #expect(model.services.first?.schedule?.frequency == .weekly, "the save answer replaced the waiting schedule")
        await settle()
        clock.advance(by: .seconds(0.6))
        await poll { server.requests.contains { $0.path.hasSuffix("/playlist-schedule") } }
        try? await Task.sleep(for: .milliseconds(150))
        let schedule = try #require(model.services.first?.schedule)
        #expect(schedule.frequency == .weekly)
        #expect(schedule.hour == 6)
    }

    /// A list answer read before a disconnect does not bring the linked service back.
    @Test func lateListAnswerDoesNotUndoADisconnect() async throws {
        let releaseLoad = Locked(false)
        let loads = Locked(0)
        let server = StubServer { request in
            if request.method == "GET" {
                let number = loads.update { value -> Int in
                    value += 1
                    return value
                }
                if number == 2 {
                    while !releaseLoad.get() {
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                }
                return answer(providerJSON())
            }
            return StubResponse(status: 204, headers: [:], body: .data(Data()))
        }
        defer {
            releaseLoad.set(true)
            server.stop()
        }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let model = makeModel(server: server, client: client, clock: ManualClock())
        await model.load()
        let slow = Task { await model.load() }
        await poll { loads.get() == 2 }
        let error = await model.disconnect(slug: "fixdisc")
        #expect(error == nil)
        #expect(model.services.first?.isLinked == false)
        releaseLoad.set(true)
        await slow.value
        #expect(model.services.first?.isLinked == false, "a slow list answer brought the linked service back")
    }

    /// Closing the session sends a waiting schedule at once.
    @Test func closingSendsAWaitingSchedule() async throws {
        let server = StubServer { request in
            if request.method == "GET" {
                return answer(providerJSON())
            }
            return answer(serviceJSON(frequency: "daily", time: "07:00"))
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let model = makeModel(server: server, client: client, clock: ManualClock())
        await model.load()

        model.setSchedule(slug: "fixdisc", frequency: .daily, hour: 7, minute: 0)
        await model.close()
        let put = try #require(server.requests.first { $0.method == "PUT" })
        #expect(put.bodyString?.contains("07:00") == true)
    }

    /// Disconnect drops a waiting schedule and marks the service unlinked.
    @Test func disconnectDropsAWaitingSchedule() async throws {
        let server = StubServer { request in
            if request.method == "GET" {
                return answer(providerJSON())
            }
            return StubResponse(status: 204, headers: [:], body: .data(Data()))
        }
        defer { server.stop() }
        let client = HTTPClient(log: HSLog { _, _ in })
        defer { client.invalidate() }
        let clock = ManualClock()
        let model = makeModel(server: server, client: client, clock: clock)
        await model.load()

        model.setSchedule(slug: "fixdisc", frequency: .daily, hour: 7, minute: 0)
        let error = await model.disconnect(slug: "fixdisc")
        #expect(error == nil)
        clock.advance(by: .seconds(2))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!server.requests.contains { $0.path.hasSuffix("/playlist-schedule") }, "a waiting schedule was sent after Disconnect")
        #expect(model.services.first?.isLinked == false)
        #expect(model.services.first?.schedule == nil)
    }
}

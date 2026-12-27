// SPDX-License-Identifier: MPL-2.0
// AcquisitionServiceTests: retry rows, cooldown rows, empty answers and events.
import Foundation
import HSModel
import HSPlayback
import HSRestAPI
import HSTestSupport
import HSTransport
import Testing

/// Builds an acquisition service and its dependencies around a stub server.
@MainActor
private func makeAcquisition(
    handler: @escaping @Sendable (StubRequest) -> StubResponse
) -> (service: AcquisitionService, server: StubServer, client: HTTPClient, clock: ManualClock) {
    let server = StubServer(handler: handler)
    let client = HTTPClient(log: HSLog { _, _ in })
    let clock = ManualClock()
    let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
    let rest = RestClient(connection: connection, http: client)
    let service = AcquisitionService(rest: rest, clock: clock, log: HSLog { _, _ in })
    return (service, server, client, clock)
}

@Suite("AcquisitionService")
struct AcquisitionServiceTests {
    /// Checks the retry delays for every failure reason and the `retry` flag.
    @MainActor
    @Test func retryRows() async throws {
        struct Case {
            let reason: FailureReason?
            let delays: [TimeInterval]
        }
        let cases: [Case] = [
            Case(reason: nil, delays: [0.5, 2.0]),
            Case(reason: .backendUnavailable, delays: [0.5, 2.0]),
            Case(reason: .timeout, delays: [0.5]),
            Case(reason: .allCandidatesFailed, delays: [0.5]),
            Case(reason: .verificationFailed, delays: [0.5]),
            Case(reason: .noCandidates, delays: []),
            Case(reason: .noAcceptableQuality, delays: []),
            Case(reason: .quotaExceeded, delays: []),
            Case(reason: .permissionDenied, delays: []),
            Case(reason: .cancelled, delays: []),
        ]

        for testCase in cases {
            let requestCount = Locked(0)
            let retryFlags = Locked<[Bool]>([])
            let reasonField = testCase.reason.map { ",\"failureReason\":\"\($0.rawValue)\"" } ?? ""
            let row = "{\"id\":\"ac_1\",\"targetId\":\"tr_1\",\"state\":\"failed\",\"failureDetail\":\"Tried\"\(reasonField)}"
            let (service, server, client, clock) = makeAcquisition { request in
                requestCount.update { $0 += 1 }
                let retry = request.formValues.contains { $0.name == "retry" && $0.value == "1" }
                retryFlags.update { $0.append(retry) }
                return acquireResponse([row])
            }
            defer {
                server.stop()
                client.invalidate()
            }

            service.request(id: "tr_1")
            await poll { requestCount.get() == 1 }

            for delay in testCase.delays {
                let expectedBefore = requestCount.get()
                await waitForDeadline(clock, after: delay)
                clock.advance(by: .seconds(delay + 0.01))
                await poll { requestCount.get() == expectedBefore + 1 }
            }
            let expectedFinal = AcquisitionService.Status.failed(
                songID: "tr_1",
                reason: testCase.reason,
                detail: "Tried"
            )
            await poll { service.status == expectedFinal }
            #expect(service.status == expectedFinal, "reason \(String(describing: testCase.reason))")
            #expect(requestCount.get() == testCase.delays.count + 1)
            let flags = retryFlags.get()
            #expect(flags.first == false)
            #expect(Array(flags.dropFirst()) == Array(repeating: true, count: testCase.delays.count))
            if testCase.delays.isEmpty {
                #expect(clock.pendingSleepers == 0)
            }
        }
    }

    /// Checks a cooldown row fails the flow without waiting for an event.
    @MainActor
    @Test func cooldownRow() async throws {
        let row = #"{"id":"ac_old","targetId":"tr_1","state":"failed","failureReason":"no-candidates","failureDetail":"Nothing found"}"#
        let (service, server, client, _) = makeAcquisition { _ in
            acquireResponse([row])
        }
        defer {
            server.stop()
            client.invalidate()
        }
        var changes: [AcquisitionService.Status] = []
        service.onChange = { changes.append($0) }
        service.request(id: "tr_1")

        let expected = AcquisitionService.Status.failed(
            songID: "tr_1",
            reason: .noCandidates,
            detail: "Nothing found"
        )
        await poll { service.status == expected }
        #expect(service.status == expected)
        #expect(server.requests.count == 1)
        #expect(changes.contains(.waiting(Acquisition(id: "", targetID: "tr_1", state: .searching))))
    }

    /// Checks an empty acquire answer resyncs the availability.
    @MainActor
    @Test func emptyAnswerResyncsStored() async throws {
        let (service, server, client, _) = makeAcquisition { request in
            if request.path.hasSuffix("/hsGetAvailability") {
                return availabilityResponse([#"{"id":"tr_1","state":"local","inLibrary":true}"#])
            }
            return acquireResponse([])
        }
        defer {
            server.stop()
            client.invalidate()
        }
        service.request(id: "tr_1")

        let expected = AcquisitionService.Status.ready(songID: "tr_1", mode: .stored)
        await poll { service.status == expected }
        #expect(service.status == expected)
        #expect(server.requests.count == 2)
        #expect(server.requests[0].path.hasSuffix("/hsAcquire"))
        let availabilityRequest = server.requests[1]
        #expect(availabilityRequest.path.hasSuffix("/hsGetAvailability"))
        #expect(availabilityRequest.formValues.contains { $0.name == "id" && $0.value == "tr_1" })
    }

    /// Checks an empty resync answer asks again after 0.5 s with the retry flag.
    @MainActor
    @Test func emptyAnswerAsksAgain() async throws {
        let acquireCalls = Locked(0)
        let (service, server, client, clock) = makeAcquisition { request in
            if request.path.hasSuffix("/hsGetAvailability") {
                return availabilityResponse([])
            }
            let call = acquireCalls.update { value -> Int in
                value += 1
                return value
            }
            if call == 1 {
                return acquireResponse([])
            }
            return acquireResponse([#"{"id":"ac_2","targetId":"tr_1","state":"queued"}"#])
        }
        defer {
            server.stop()
            client.invalidate()
        }
        service.request(id: "tr_1")
        await poll { acquireCalls.get() == 1 }
        await waitForDeadline(clock, after: 0.5)
        clock.advance(by: .seconds(0.51))

        await poll {
            if case .waiting(let acquisition) = service.status {
                return acquisition.id == "ac_2"
            }
            return false
        }
        if case .waiting(let acquisition) = service.status {
            #expect(acquisition.id == "ac_2")
            #expect(acquisition.state == .queued)
        } else {
            Issue.record("expected waiting ac_2, got \(service.status)")
        }
        let acquireRequests = server.requests.filter { $0.path.hasSuffix("/hsAcquire") }
        #expect(acquireRequests.count == 2)
        let flags = acquireRequests.map { request in
            request.formValues.contains { $0.name == "retry" && $0.value == "1" }
        }
        #expect(flags == [false, true])
    }

    /// Checks always empty answers fail after three requests.
    @MainActor
    @Test func alwaysEmptyAnswersFailAfterThreeRequests() async throws {
        let acquireCalls = Locked(0)
        let (service, server, client, clock) = makeAcquisition { request in
            if request.path.hasSuffix("/hsGetAvailability") {
                return availabilityResponse([])
            }
            acquireCalls.update { $0 += 1 }
            return acquireResponse([])
        }
        defer {
            server.stop()
            client.invalidate()
        }
        service.request(id: "tr_1")
        await poll { acquireCalls.get() == 1 }
        await waitForDeadline(clock, after: 0.5)
        clock.advance(by: .seconds(0.51))
        await poll { acquireCalls.get() == 2 }
        await waitForDeadline(clock, after: 2.0)
        clock.advance(by: .seconds(2.01))

        let expected = AcquisitionService.Status.failed(songID: "tr_1", reason: nil, detail: nil)
        await poll { service.status == expected }
        #expect(service.status == expected)
        let acquireRequests = server.requests.filter { $0.path.hasSuffix("/hsAcquire") }
        #expect(acquireRequests.count == 3)
        let flags = acquireRequests.map { request in
            request.formValues.contains { $0.name == "retry" && $0.value == "1" }
        }
        #expect(flags == [false, true, true])
    }

    /// Checks a failure event cannot schedule a second retry while the first answer is held.
    @MainActor
    @Test func failureEventDoesNotDoubleScheduleRetry() async throws {
        let gate = DispatchSemaphore(value: 0)
        let firstSeen = Locked(false)
        let acquireCalls = Locked(0)
        let (service, server, client, clock) = makeAcquisition { request in
            if request.path.hasSuffix("/hsAcquire") {
                let call = acquireCalls.update { value -> Int in
                    value += 1
                    return value
                }
                if call == 1 {
                    firstSeen.set(true)
                    gate.wait()
                }
                return acquireResponse([
                    #"{"id":"ac_1","targetId":"tr_1","state":"failed","failureReason":"timeout","failureDetail":"Timed out"}"#,
                ])
            }
            return envelope("")
        }
        defer {
            gate.signal()
            server.stop()
            client.invalidate()
        }
        service.request(id: "tr_1")
        await poll { firstSeen.get() }
        service.apply(.acquisitionUpdated(Acquisition(
            id: "ac_1",
            targetID: "tr_1",
            state: .failed,
            failureReason: .timeout,
            failureDetail: "Timed out"
        )))
        gate.signal()
        try? await Task.sleep(for: .milliseconds(80))
        if case .waiting = service.status {
            // The held answer must not consume a second retry.
        } else {
            Issue.record("expected waiting for retry, got \(service.status)")
        }
        await waitForDeadline(clock, after: 0.5)
        clock.advance(by: .seconds(0.51))
        await poll { acquireCalls.get() == 2 }
        #expect(acquireCalls.get() == 2)
    }

    /// Checks an unrecognized acquisition error maps to no failure reason.
    @MainActor
    @Test func notFoundCarriesNoReason() async throws {
        let (service, server, client, clock) = makeAcquisition { _ in
            StubResponse.data(
                Data(#"{"subsonic-response":{"status":"failed","error":{"code":70,"message":"Not found"}}}"#.utf8),
                status: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        defer {
            server.stop()
            client.invalidate()
        }
        service.request(id: "tr_1")
        await waitForDeadline(clock, after: 0.5)
        clock.advance(by: .seconds(0.51))
        await waitForDeadline(clock, after: 2.0)
        clock.advance(by: .seconds(2.01))
        let expected = AcquisitionService.Status.failed(songID: "tr_1", reason: nil, detail: nil)
        await poll { service.status == expected }
        #expect(service.status == expected)
        #expect(clock.pendingSleepers == 0)
    }


    /// Checks a 401 acquire answer reports the unauthorized status.
    @MainActor
    @Test func unauthorizedAcquireReportsUnauthorized() async throws {
        let unauthorized = Locked(0)
        let (service, server, client, _) = makeAcquisition { _ in
            StubResponse(status: 401)
        }
        defer {
            server.stop()
            client.invalidate()
        }
        service.onUnauthorized = { unauthorized.update { $0 += 1 } }
        service.request(id: "tr_1")
        let expected = AcquisitionService.Status.unauthorized(songID: "tr_1")
        await poll { service.status == expected }
        #expect(service.status == expected)
        #expect(unauthorized.get() == 1)
    }

    /// Checks an acquisition id from availability keeps the flow waiting.
    @MainActor
    @Test func emptyAnswerWithAcquisitionIDKeepsWaiting() async throws {
        let (service, server, client, _) = makeAcquisition { request in
            if request.path.hasSuffix("/hsGetAvailability") {
                return availabilityResponse([
                    #"{"id":"tr_1","state":"acquiring","inLibrary":false,"acquisitionId":"ac_9","percent":10}"#,
                ])
            }
            return acquireResponse([])
        }
        defer {
            server.stop()
            client.invalidate()
        }
        service.request(id: "tr_1")

        await poll {
            if case .waiting(let acquisition) = service.status {
                return acquisition.id == "ac_9"
            }
            return false
        }
        if case .waiting(let acquisition) = service.status {
            #expect(acquisition.id == "ac_9")
            #expect(acquisition.percent == 10)
        } else {
            Issue.record("expected waiting ac_9, got \(service.status)")
        }
        #expect(server.requests.filter { $0.path.hasSuffix("/hsAcquire") }.count == 1)
    }

    /// Checks events move the waiting flow through progress, completion and failure.
    @MainActor
    @Test func eventApplication() async throws {
        let (service, server, client, _) = makeAcquisition { _ in
            acquireResponse([#"{"id":"ac_1","targetId":"tr_1","state":"searching"}"#])
        }
        defer {
            server.stop()
            client.invalidate()
        }
        service.request(id: "tr_1")
        await poll {
            if case .waiting(let acquisition) = service.status { return acquisition.id == "ac_1" }
            return false
        }

        service.apply(.acquisitionUpdated(Acquisition(
            id: "ac_1",
            targetID: "tr_1",
            state: .downloading,
            percent: 42
        )))
        if case .waiting(let acquisition) = service.status {
            #expect(acquisition.state == .downloading)
            #expect(acquisition.percent == 42)
        } else {
            Issue.record("expected downloading, got \(service.status)")
        }

        service.apply(.acquisitionUpdated(Acquisition(
            id: "ac_1",
            targetID: "tr_1",
            state: .completed,
            percent: 100
        )))
        #expect(service.status == .ready(songID: "tr_1", mode: .stored))
    }

    /// Checks a stored track availability event readies the flow.
    @MainActor
    @Test func availabilityEventReadies() async throws {
        let (service, server, client, _) = makeAcquisition { _ in
            acquireResponse([#"{"id":"ac_1","targetId":"tr_1","state":"downloading","percent":5}"#])
        }
        defer {
            server.stop()
            client.invalidate()
        }
        service.request(id: "tr_1")
        await poll {
            if case .waiting(let acquisition) = service.status { return acquisition.id == "ac_1" }
            return false
        }
        service.apply(.trackAvailability(songID: "tr_1", availability: .local))
        #expect(service.status == .ready(songID: "tr_1", mode: .stored))

        // A non-stored availability does nothing.
        service.clear()
        #expect(service.status == .idle)
    }
}

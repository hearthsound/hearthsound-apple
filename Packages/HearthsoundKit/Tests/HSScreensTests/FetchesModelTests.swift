// SPDX-License-Identifier: MPL-2.0
// FetchesModelTests: the active acquisition list, reloads, paging, titles, and Cancel.
import Foundation
import HSEvents
import HSModel
import HSNativeAPI
import HSRestAPI
import HSScreens
import HSTestSupport
import HSTransport
import Testing

/// One acquisition row as the server sends it.
private func rowJSON(_ id: String, target: String, state: String = "downloading", extra: String = "") -> String {
    let separator = extra.isEmpty ? "" : ","
    return "{\"id\":\"\(id)\",\"targetId\":\"\(target)\",\"state\":\"\(state)\"\(separator)\(extra)}"
}

/// A `hsGetAcquisitions` answer with the given rows.
private func acquisitionsAnswer(_ rows: [String]) -> StubResponse {
    restEnvelope("\"acquisitions\":{\"acquisition\":[\(rows.joined(separator: ","))]}")
}

/// A `getSong` answer with a stored flac file for the given id.
private func songAnswer(_ id: String) -> StubResponse {
    restEnvelope(
        """
        "song":{"id":"\(id)","title":"Title \(id)","artist":"Artist \(id)",\
        "albumId":"al_1","contentType":"audio/flac","suffix":"flac","size":1,"duration":100,\
        "hearthsound":{"availability":"local","inLibrary":true}}
        """
    )
}

/// An album page answer for one album.
private let albumPageAnswer = """
{"id":"al_1","title":"Sample Album 1","displayArtist":"Sample Artist",\
"artists":[{"id":"ar_1","name":"Sample Artist"}],"genres":[],"hasImage":true,"inLibrary":true,\
"liked":false,"disliked":false,"moreByArtist":[],"complete":true,"tracks":[]}
"""

/// A model over a stub server, with the clients it reads through.
@MainActor
private final class FetchesHarness {
    let server: StubServer
    let client: HTTPClient
    let native: NativeAPI
    let rest: RestClient
    let model: FetchesModel

    /// Creates a harness around a stub handler.
    ///
    /// - Parameter handler: The stub server handler.
    init(handler: @escaping @Sendable (StubRequest) -> StubResponse) {
        let server = StubServer(handler: handler)
        let client = HTTPClient(log: HSLog { _, _ in })
        let connection = ServerConnection(address: server.baseURL, apiKey: "k", clientName: "c")
        self.server = server
        self.client = client
        self.native = NativeAPI(connection: connection, http: client)
        self.rest = RestClient(connection: connection, http: client)
        self.model = FetchesModel(native: native, rest: rest)
    }

    /// Stops the server and invalidates the client.
    func shutdown() {
        client.invalidate()
        server.stop()
    }

    /// The requests to one path.
    ///
    /// - Parameter suffix: The path ending.
    /// - Returns: The matching requests, in order.
    func requests(_ suffix: String) -> [StubRequest] {
        server.requests.filter { $0.path.hasSuffix(suffix) }
    }
}

@MainActor
@Suite("Fetches model")
struct FetchesModelTests {
    /// The list loads with the server's maximum page, and a row shows its progress.
    @Test func firstPageLoads() async throws {
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([
                    rowJSON("ac_1", target: "tr_1", extra: "\"percent\":42"),
                    rowJSON("ac_2", target: "tr_2", state: "searching"),
                ])
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let model = harness.model
        #expect(model.rows.isEmpty)
        #expect(!model.hasLoaded)
        #expect(model.count == 0)

        await model.refresh()
        #expect(model.hasLoaded)
        #expect(model.rows.map(\.id) == ["ac_1", "ac_2"])
        #expect(model.rows[0].status == .downloading(percent: 42))
        #expect(model.rows[1].status == .searchingSources)
        #expect(model.count == 2)
        #expect(model.isComplete)
        #expect(model.error == nil)
        let request = try #require(harness.requests("/rest/hsGetAcquisitions").first)
        #expect(request.formValues.first { $0.name == "count" }?.value == "500")
        #expect(request.formValues.first { $0.name == "offset" }?.value == "0")
    }

    /// While the first read runs the list is loading; when it fails the error is kept, and Try Again reads again.
    @Test func loadingAndFailure() async throws {
        let gate = DispatchSemaphore(value: 0)
        let gated = Locked(false)
        let fail = Locked(true)
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                if !gated.get() {
                    gated.set(true)
                    gate.wait()
                }
                if fail.get() {
                    return StubResponse(status: 500)
                }
                return acquisitionsAnswer([rowJSON("ac_1", target: "tr_1")])
            }
            return restEnvelope("")
        }
        defer {
            gate.signal()
            harness.shutdown()
        }
        let model = harness.model
        let read = Task { await model.refresh() }
        await poll { harness.requests("/rest/hsGetAcquisitions").count == 1 }
        #expect(model.isLoading)
        #expect(!model.hasLoaded)
        gate.signal()
        await read.value
        #expect(!model.isLoading)
        #expect(!model.hasLoaded)
        #expect(model.error == .server(status: 500))
        #expect(model.rows.isEmpty)

        fail.set(false)
        await model.refresh()
        #expect(model.error == nil)
        #expect(model.hasLoaded)
        #expect(model.rows.map(\.id) == ["ac_1"])
    }

    /// A reload drops unfinished rows the answer no longer has, keeps rows whose end was seen, and opening the
    /// screen clears the ended rows.
    @Test func reloadKeepsEndedRowsUntilTheScreenOpensAgain() async throws {
        let answer = Locked<[String]>([])
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer(answer.get())
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let model = harness.model
        answer.set([rowJSON("ac_1", target: "tr_1"), rowJSON("ac_2", target: "tr_2")])
        await model.refresh()
        model.apply(.acquisitionUpdated(Acquisition(id: "ac_2", targetID: "tr_2", state: .completed)))
        #expect(model.rows.map(\.id) == ["ac_1", "ac_2"])
        #expect(model.rows[1].status == .done)
        #expect(model.count == 1)

        // ac_1 left the active list without an end seen, so it goes; ac_2 ended and stays.
        answer.set([rowJSON("ac_3", target: "tr_3")])
        await model.refresh()
        #expect(model.rows.map(\.id) == ["ac_3", "ac_2"])
        #expect(model.rows[1].status == .done)
        #expect(model.count == 1)

        // Opening the screen clears rows whose end was seen earlier.
        answer.set([rowJSON("ac_3", target: "tr_3")])
        await model.screenAppeared()
        #expect(model.rows.map(\.id) == ["ac_3"])
    }

    /// An event for an acquisition the list has not read is added on top, and later events update it in place.
    @Test func unknownEventIsAddedOnTop() async throws {
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([rowJSON("ac_1", target: "tr_1")])
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let model = harness.model
        await model.refresh()
        model.apply(.acquisitionUpdated(Acquisition(id: "ac_9", targetID: "tr_9", state: .searching)))
        #expect(model.rows.map(\.id) == ["ac_9", "ac_1"])
        #expect(model.count == 2)
        model.apply(.acquisitionUpdated(Acquisition(id: "ac_9", targetID: "tr_9", state: .downloading, percent: 10)))
        #expect(model.rows.map(\.id) == ["ac_9", "ac_1"])
        #expect(model.rows[0].acquisition.percent == 10)
        #expect(model.rows[0].status == .downloading(percent: 10))
    }

    /// An event that arrived before the first list answer survives the reload, and a row that ends stays with its
    /// result while the list is open.
    @Test func eventBeforeTheListAnswerAndEndWhileOpen() async throws {
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([rowJSON("ac_2", target: "tr_2", state: "searching")])
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let model = harness.model
        model.apply(.acquisitionUpdated(Acquisition(id: "ac_1", targetID: "tr_1", state: .completed)))
        model.apply(.acquisitionUpdated(Acquisition(id: "ac_2", targetID: "tr_2", state: .searching)))
        await model.refresh()
        #expect(model.rows.map(\.id) == ["ac_2", "ac_1"])
        #expect(model.rows[1].status == .done)
        #expect(model.count == 1)

        model.apply(.acquisitionUpdated(Acquisition(id: "ac_2", targetID: "tr_2", state: .cancelled)))
        #expect(model.rows[0].status == .cancelled)
        #expect(model.rows[0].isEnded)
        #expect(model.count == 0)
    }

    /// A later page is read at the end of the list, skipping rows already shown, and reading stops at the end.
    @Test func nextPageAppendsUnseenRows() async throws {
        let firstPage = (0..<500).map { rowJSON("ac_\($0)", target: "tr_\($0)") }
        let harness = FetchesHarness { request in
            guard request.path.hasSuffix("/rest/hsGetAcquisitions") else { return restEnvelope("") }
            let offset = request.formValues.first { $0.name == "offset" }?.value ?? "0"
            if offset == "0" {
                return acquisitionsAnswer(firstPage)
            }
            return acquisitionsAnswer([rowJSON("ac_1", target: "tr_1"), rowJSON("ac_500", target: "tr_500")])
        }
        defer { harness.shutdown() }
        let model = harness.model
        await model.refresh()
        #expect(model.rows.count == 500)
        #expect(!model.isComplete)
        #expect(harness.requests("/rest/hsGetAcquisitions").count == 1)

        await model.loadNextPage()
        #expect(model.rows.count == 501)
        #expect(model.rows.last?.id == "ac_500")
        #expect(model.isComplete)
        #expect(harness.requests("/rest/hsGetAcquisitions").last?.formValues.first { $0.name == "offset" }?.value == "500")

        await model.loadNextPage()
        #expect(harness.requests("/rest/hsGetAcquisitions").count == 2)
    }

    /// A failed later page keeps the rows and Try Again reads the same page again.
    @Test func nextPageFailureAndRetry() async throws {
        let fail = Locked(true)
        let firstPage = (0..<500).map { rowJSON("ac_\($0)", target: "tr_\($0)") }
        let harness = FetchesHarness { request in
            guard request.path.hasSuffix("/rest/hsGetAcquisitions") else { return restEnvelope("") }
            let offset = request.formValues.first { $0.name == "offset" }?.value ?? "0"
            if offset == "0" {
                return acquisitionsAnswer(firstPage)
            }
            if fail.get() {
                return StubResponse(status: 500)
            }
            return acquisitionsAnswer([rowJSON("ac_500", target: "tr_500")])
        }
        defer { harness.shutdown() }
        let model = harness.model
        await model.refresh()
        await model.loadNextPage()
        #expect(model.pageError == .server(status: 500))
        #expect(model.rows.count == 500)
        await model.loadNextPage()
        #expect(harness.requests("/rest/hsGetAcquisitions").count == 2, "a failed page is not asked for again by the list")
        fail.set(false)
        await model.retryNextPage()
        #expect(model.pageError == nil)
        #expect(model.rows.count == 501)
        #expect(model.isComplete)
    }

    /// Only rows on screen are looked up; titles are kept for the session; a failed lookup shows an unknown name.
    @Test func titlesForRowsOnScreenAndFailures() async throws {
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([
                    rowJSON("ac_1", target: "tr_1"),
                    rowJSON("ac_2", target: "tr_2"),
                    rowJSON("ac_3", target: "tr_bad"),
                ])
            }
            if request.path.hasSuffix("/rest/getSong") {
                let id = request.formValues.first { $0.name == "id" }?.value ?? ""
                if id == "tr_bad" {
                    return StubResponse(status: 404)
                }
                return songAnswer(id)
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let model = harness.model
        await model.refresh()
        model.rowAppeared("ac_1")
        await poll { model.lookup(for: "tr_1") != nil }
        #expect(model.lookup(for: "tr_1") == .known(title: "Title tr_1", artist: "Artist tr_1", artworkID: "al_1"))
        #expect(model.lookup(for: "tr_2") == nil)
        #expect(harness.requests("/rest/getSong").count == 1, "rows off screen were looked up")
        model.rowAppeared("ac_1")
        model.rowAppeared("ac_2")
        model.rowAppeared("ac_3")
        await poll { model.lookup(for: "tr_2") != nil && model.lookup(for: "tr_bad") != nil }
        #expect(model.lookup(for: "tr_2") == .known(title: "Title tr_2", artist: "Artist tr_2", artworkID: "al_1"))
        #expect(model.lookup(for: "tr_bad") == .unknown)
        #expect(harness.requests("/rest/getSong").count == 3)
        model.rowAppeared("ac_1")
        model.rowAppeared("ac_3")
        try? await Task.sleep(for: .milliseconds(60))
        #expect(harness.requests("/rest/getSong").count == 3, "titles are kept for the session")
    }

    /// Titles are looked up four at a time.
    @Test func fourTitlesAtATime() async throws {
        let inFlight = Locked(0)
        let most = Locked(0)
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer((1...6).map { rowJSON("ac_\($0)", target: "tr_\($0)") })
            }
            if request.path.hasSuffix("/rest/getSong") {
                inFlight.update { value -> Int in
                    value += 1
                    return value
                }
                most.update { value in
                    value = max(value, inFlight.get())
                }
                usleep(120_000)
                inFlight.update { $0 -= 1 }
                return songAnswer(request.formValues.first { $0.name == "id" }?.value ?? "")
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let model = harness.model
        await model.refresh()
        for index in 1...6 {
            model.rowAppeared("ac_\(index)")
        }
        await poll { (1...6).allSatisfy { model.lookup(for: "tr_\($0)") != nil } }
        #expect(most.get() == 4, "the lookups ran \(most.get()) at a time")
        #expect(harness.requests("/rest/getSong").count == 6)
    }

    /// An album target is read from its page.
    @Test func albumTargetUsesItsPage() async throws {
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([
                    rowJSON("ac_1", target: "al_1", state: "queued", extra: "\"awaitingSource\":true"),
                ])
            }
            if request.path == "/api/v1/albums/al_1" {
                return json(albumPageAnswer)
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let model = harness.model
        await model.refresh()
        #expect(model.rows[0].status == .waitingForSource)
        model.rowAppeared("ac_1")
        await poll { model.lookup(for: "al_1") != nil }
        #expect(model.lookup(for: "al_1") == .known(title: "Sample Album 1", artist: "Sample Artist", artworkID: "al_1"))
        #expect(harness.server.requests.contains { $0.path == "/api/v1/albums/al_1" })
        #expect(harness.requests("/rest/getSong").isEmpty)
    }

    /// A refused title lookup opens Sign In, is not kept, and is tried again after the new key arrives.
    @Test func refusedTitleLookupWaitsForANewKey() async throws {
        let refuse = Locked(true)
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([rowJSON("ac_1", target: "tr_1")])
            }
            if request.path.hasSuffix("/rest/getSong") {
                if refuse.get() {
                    return json(#"{"subsonic-response":{"status":"failed","error":{"code":40}}}"#)
                }
                return songAnswer("tr_1")
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let model = harness.model
        var unauthorized = 0
        model.onUnauthorized = { unauthorized += 1 }
        await model.refresh()
        model.rowAppeared("ac_1")
        await poll { unauthorized == 1 }
        #expect(model.lookup(for: "tr_1") == nil)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(harness.requests("/rest/getSong").count == 1, "a refused lookup was tried again without a new key")

        refuse.set(false)
        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k2", clientName: "c")
        model.update(native: NativeAPI(connection: connection, http: harness.client), rest: RestClient(connection: connection, http: harness.client))
        await poll { model.lookup(for: "tr_1") != nil }
        #expect(model.lookup(for: "tr_1") == .known(title: "Title tr_1", artist: "Artist tr_1", artworkID: "al_1"))
        #expect(harness.requests("/rest/getSong").count == 2)
    }

    /// Cancel shows Cancelling until the answer arrives, then the row is Cancelled and no longer counts.
    @Test func cancelShowsCancellingUntilTheAnswer() async throws {
        let gate = DispatchSemaphore(value: 0)
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([rowJSON("ac_1", target: "tr_1", extra: "\"percent\":42")])
            }
            if request.path.hasSuffix("/rest/hsCancelAcquisition") {
                gate.wait()
                return restEnvelope("")
            }
            return restEnvelope("")
        }
        defer {
            gate.signal()
            harness.shutdown()
        }
        let model = harness.model
        await model.refresh()
        #expect(model.count == 1)
        let cancel = Task { await model.cancel("ac_1") }
        await poll { model.rows.first?.cancel == .cancelling }
        #expect(model.rows[0].status == .cancelling)
        #expect(model.count == 1)
        gate.signal()
        await cancel.value
        #expect(model.rows[0].acquisition.state == .cancelled)
        #expect(model.rows[0].status == .cancelled)
        #expect(model.rows[0].cancel == .idle)
        #expect(model.count == 0)
        #expect(harness.requests("/rest/hsCancelAcquisition").first?.formValues.first { $0.name == "id" }?.value == "ac_1")
    }

    /// An event that ends the row before the answer clears Cancelling and shows the end.
    @Test func cancelEventBeforeTheAnswer() async throws {
        let gate = DispatchSemaphore(value: 0)
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([rowJSON("ac_1", target: "tr_1")])
            }
            if request.path.hasSuffix("/rest/hsCancelAcquisition") {
                gate.wait()
                return restEnvelope("")
            }
            return restEnvelope("")
        }
        defer {
            gate.signal()
            harness.shutdown()
        }
        let model = harness.model
        await model.refresh()
        let cancel = Task { await model.cancel("ac_1") }
        await poll { model.rows.first?.cancel == .cancelling }
        model.apply(.acquisitionUpdated(Acquisition(id: "ac_1", targetID: "tr_1", state: .cancelled)))
        #expect(model.rows[0].cancel == .idle)
        #expect(model.rows[0].status == .cancelled)
        gate.signal()
        await cancel.value
        #expect(model.rows[0].status == .cancelled)
        #expect(model.rows[0].cancel == .idle)
    }

    /// A failed cancel shows its message on the row and Cancel again works.
    @Test func cancelFailureCanBeRetried() async throws {
        let fail = Locked(true)
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([rowJSON("ac_1", target: "tr_1", extra: "\"percent\":42")])
            }
            if request.path.hasSuffix("/rest/hsCancelAcquisition") {
                if fail.get() {
                    return StubResponse(status: 500)
                }
                return restEnvelope("")
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let model = harness.model
        await model.refresh()
        await model.cancel("ac_1")
        #expect(model.rows[0].cancel == .couldNotCancel)
        #expect(model.rows[0].status == .downloading(percent: 42), "a failed cancel hides the fetch's state")
        #expect(!model.rows[0].isEnded)
        #expect(model.count == 1)

        fail.set(false)
        await model.cancel("ac_1")
        #expect(model.rows[0].cancel == .idle)
        #expect(model.rows[0].status == .cancelled)
        #expect(model.count == 0)
    }

    /// A refused cancel says the account may not cancel it; a refused key opens Sign In and leaves Cancel available.
    @Test func cancelForbiddenAndUnauthorized() async throws {
        let forbidden = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","type":"hearthsound","error":{"code":50,"message":"The request is not authorized."}}}
        """
        let first = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([rowJSON("ac_1", target: "tr_1")])
            }
            if request.path.hasSuffix("/rest/hsCancelAcquisition") {
                return json(forbidden)
            }
            return restEnvelope("")
        }
        defer { first.shutdown() }
        await first.model.refresh()
        await first.model.cancel("ac_1")
        #expect(first.model.rows[0].cancel == .forbidden)
        #expect(first.model.rows[0].status == .downloading(percent: nil))
        #expect(first.model.count == 1)

        let second = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([rowJSON("ac_1", target: "tr_1")])
            }
            if request.path.hasSuffix("/rest/hsCancelAcquisition") {
                return json(#"{"subsonic-response":{"status":"failed","error":{"code":40}}}"#)
            }
            return restEnvelope("")
        }
        defer { second.shutdown() }
        var unauthorized = 0
        second.model.onUnauthorized = { unauthorized += 1 }
        await second.model.refresh()
        await second.model.cancel("ac_1")
        #expect(unauthorized == 1)
        #expect(second.model.rows[0].cancel == .idle)
        #expect(second.model.rows[0].status == .downloading(percent: nil))
    }

    /// Sign-out forgets the list and the titles, and nothing more is read.
    @Test func stopForgetsEverything() async throws {
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([rowJSON("ac_1", target: "tr_1")])
            }
            if request.path.hasSuffix("/rest/getSong") {
                return songAnswer("tr_1")
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let model = harness.model
        await model.refresh()
        model.rowAppeared("ac_1")
        await poll { model.lookup(for: "tr_1") != nil }
        model.stop()
        #expect(model.rows.isEmpty)
        #expect(model.lookup(for: "tr_1") == nil)
        #expect(model.count == 0)
        #expect(!model.hasLoaded)
        let reads = harness.requests("/rest/hsGetAcquisitions").count
        await model.refresh()
        #expect(harness.requests("/rest/hsGetAcquisitions").count == reads)
    }

    /// A lookup that failed for now shows an unknown name and is read again once the list read succeeds, while a
    /// song the server says is gone stays unknown.
    @Test func failedLookupIsRetriedAfterAListRead() async throws {
        let fail = Locked(true)
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                return acquisitionsAnswer([
                    rowJSON("ac_1", target: "tr_1"),
                    rowJSON("ac_2", target: "tr_gone"),
                ])
            }
            if request.path.hasSuffix("/rest/getSong") {
                let id = request.formValues.first { $0.name == "id" }?.value ?? ""
                if id == "tr_gone" {
                    return StubResponse(status: 404)
                }
                if fail.get() {
                    return StubResponse(status: 500)
                }
                return songAnswer(id)
            }
            return restEnvelope("")
        }
        defer { harness.shutdown() }
        let model = harness.model
        await model.refresh()
        model.rowAppeared("ac_1")
        model.rowAppeared("ac_2")
        await poll { model.lookup(for: "tr_1") == .unknown && model.lookup(for: "tr_gone") == .unknown }
        #expect(harness.requests("/rest/getSong").count == 2)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(harness.requests("/rest/getSong").count == 2, "a failed lookup was asked again without a new read")

        fail.set(false)
        await model.refresh()
        await poll { model.lookup(for: "tr_1") == .known(title: "Title tr_1", artist: "Artist tr_1", artworkID: "al_1") }
        #expect(model.lookup(for: "tr_gone") == .unknown)
        let goneReads = harness.requests("/rest/getSong").filter {
            $0.formValues.first { $0.name == "id" }?.value == "tr_gone"
        }
        #expect(goneReads.count == 1, "a song the server says is gone was read again")
    }

    /// A list answer read before an event or a cancel answer never undoes it.
    @Test func olderListAnswerNeverUndoesEventsOrCancel() async throws {
        let answer = Locked<[String]>([rowJSON("ac_1", target: "tr_1", extra: "\"percent\":90")])
        let holdList = Locked(false)
        let listGate = DispatchSemaphore(value: 0)
        let cancelGate = DispatchSemaphore(value: 0)
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                if holdList.get() {
                    listGate.wait()
                }
                return acquisitionsAnswer(answer.get())
            }
            if request.path.hasSuffix("/rest/hsCancelAcquisition") {
                cancelGate.wait()
                return restEnvelope("")
            }
            return restEnvelope("")
        }
        defer {
            listGate.signal()
            cancelGate.signal()
            harness.shutdown()
        }
        let model = harness.model
        await model.refresh()
        #expect(model.rows.map(\.id) == ["ac_1"])

        // The read is in flight and still sees ac_1 downloading; meanwhile ac_1 completes.
        holdList.set(true)
        let read = Task { await model.refresh() }
        await poll { harness.requests("/rest/hsGetAcquisitions").count == 2 }
        model.apply(.acquisitionUpdated(Acquisition(id: "ac_1", targetID: "tr_1", state: .completed)))
        holdList.set(false)
        listGate.signal()
        await read.value
        #expect(model.rows[0].status == .done, "an older answer undid a seen end")
        #expect(model.count == 0)

        // A late unfinished event never undoes the end either.
        model.apply(.acquisitionUpdated(Acquisition(id: "ac_1", targetID: "tr_1", state: .downloading, percent: 90)))
        #expect(model.rows[0].status == .done)

        // A new acquisition arrives by event while a read that lacks it is in flight.
        answer.set([
            rowJSON("ac_1", target: "tr_1", extra: "\"percent\":90"),
            rowJSON("ac_2", target: "tr_2", extra: "\"percent\":90"),
        ])
        holdList.set(true)
        let second = Task { await model.refresh() }
        await poll { harness.requests("/rest/hsGetAcquisitions").count == 3 }
        model.apply(.acquisitionUpdated(Acquisition(id: "ac_9", targetID: "tr_9", state: .queued)))
        holdList.set(false)
        listGate.signal()
        await second.value
        #expect(model.rows.map(\.id) == ["ac_1", "ac_2", "ac_9"], "an older answer dropped a new row")

        // While a cancel is in flight, a read that no longer has the row keeps it until the answer arrives.
        answer.set([])
        let cancel = Task { await model.cancel("ac_2") }
        await poll { model.rows.first { $0.id == "ac_2" }?.cancel == .cancelling }
        await model.refresh()
        #expect(model.rows.first { $0.id == "ac_2" }?.status == .cancelling, "a cancelling row disappeared")
        cancelGate.signal()
        await cancel.value
        #expect(model.rows.first { $0.id == "ac_2" }?.status == .cancelled)
    }

    /// Leaving the screen while a read runs does not turn the read into a failure.
    @Test func cancelledCallerDoesNotFailTheRead() async throws {
        let gate = DispatchSemaphore(value: 0)
        let gated = Locked(false)
        let harness = FetchesHarness { request in
            if request.path.hasSuffix("/rest/hsGetAcquisitions") {
                if !gated.get() {
                    gated.set(true)
                    gate.wait()
                }
                return acquisitionsAnswer([rowJSON("ac_1", target: "tr_1")])
            }
            return restEnvelope("")
        }
        defer {
            gate.signal()
            harness.shutdown()
        }
        let model = harness.model
        let read = Task { await model.refresh() }
        await poll { harness.requests("/rest/hsGetAcquisitions").count == 1 }
        read.cancel()
        gate.signal()
        await read.value
        await poll { !model.rows.isEmpty }
        #expect(model.error == nil)
        #expect(!model.isLoading)
        #expect(model.rows.map(\.id) == ["ac_1"])
    }

    /// The next page asks from no later than the active rows the list gave, so rows dropped on the server do not
    /// make it skip unseen ones, and a refresh reads every page the list showed before.
    @Test func nextPageOffsetAndMultiPageReload() async throws {
        let firstPage = (0..<500).map { rowJSON("ac_\($0)", target: "tr_\($0)") }
        let secondPage = (500..<1000).map { rowJSON("ac_\($0)", target: "tr_\($0)") }
        let tailPage = [rowJSON("ac_1000", target: "tr_1000")]
        let harness = FetchesHarness { request in
            guard request.path.hasSuffix("/rest/hsGetAcquisitions") else { return restEnvelope("") }
            let offset = Int(request.formValues.first { $0.name == "offset" }?.value ?? "0") ?? 0
            switch offset {
            case 0:
                return acquisitionsAnswer(firstPage)
            case 500:
                return acquisitionsAnswer(secondPage)
            default:
                return acquisitionsAnswer(tailPage)
            }
        }
        defer { harness.shutdown() }
        let model = harness.model
        await model.refresh()
        await model.loadNextPage()
        #expect(model.rows.count == 1000)
        #expect(!model.isComplete)

        // Twenty of the first page ended: the next page asks from the active rows so nothing unseen is skipped.
        for index in 0..<20 {
            model.apply(.acquisitionUpdated(Acquisition(id: "ac_\(index)", targetID: "tr_\(index)", state: .completed)))
        }
        await model.loadNextPage()
        let offsets = harness.requests("/rest/hsGetAcquisitions").map {
            $0.formValues.first { $0.name == "offset" }?.value
        }
        #expect(offsets == ["0", "500", "980"], "offsets: \(offsets)")
        #expect(model.rows.contains { $0.id == "ac_1000" })
        #expect(model.rows.count == 1001)
        #expect(model.isComplete)

        // A refresh reads the three pages the list held again instead of cutting it back to one.
        let before = harness.requests("/rest/hsGetAcquisitions").count
        await model.refresh()
        let fresh = harness.requests("/rest/hsGetAcquisitions").dropFirst(before).map {
            $0.formValues.first { $0.name == "offset" }?.value
        }
        #expect(fresh == ["0", "500", "1000"], "refresh offsets: \(fresh)")
        #expect(model.rows.count == 1001)
        #expect(model.isComplete)
        #expect(model.hasLoaded)
    }
}

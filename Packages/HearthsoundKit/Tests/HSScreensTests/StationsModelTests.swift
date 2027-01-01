// SPDX-License-Identifier: MPL-2.0
// StationsModelTests: card taps on a station that ran out, failure marks and their timer.
import Foundation
import HSNativeAPI
import HSModel
import HSPlayback
import HSRestAPI
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// One queue item as the radio endpoints send it.
private func radioItem(_ id: String) -> String {
    "{\"id\":\"\(id)\",\"title\":\"Song \(id)\",\"artist\":\"Artist\",\"artistId\":\"ar_1\","
        + "\"album\":\"Album\",\"albumId\":\"al_1\",\"duration\":5,\"coverArt\":\"al_1\","
        + "\"availability\":\"local\",\"liked\":false,\"disliked\":false}"
}

/// What the radio stub answers.
private final class ModelStationPlan: @unchecked Sendable {
    var startReply: StubResponse = radioStartReply(items: (1...5).map { radioItem("tr_s\($0)") })
    var startCount = 0
}

/// A successful radio start answer.
private func radioStartReply(items: [String]) -> StubResponse {
    let body = "{\"id\":\"rs_1\",\"kind\":\"track\",\"title\":\"Test Radio\",\"seedId\":\"tr_1\","
        + "\"genre\":null,\"items\":[\(items.joined(separator: ","))]}"
    return json(body)
}

/// Builds a playback controller and stations model over a stub handler.
///
/// - Parameters:
///   - harness: The screens harness.
///   - name: A name unique to this controller for its store folders.
/// - Returns: The controller, its stations model and the engine.
@MainActor
private func makeStations(
    _ harness: ScreensHarness,
    name: String
) -> (PlaybackController, StationsModel, FakeEngine) {
    let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
    let engine = FakeEngine()
    let library = LibraryStore(
        accountID: name,
        supportDirectory: harness.supportDirectory,
        log: HSLog { _, _ in }
    )
    let mediaDirectory = MediaDirectory(accountID: name, cachesDirectory: harness.cachesDirectory)
    try? mediaDirectory.prepare()
    let playback = PlaybackController(
        engine: engine,
        session: FakeSession(),
        media: FakeMediaPublisher(),
        rest: RestClient(connection: connection, http: harness.client),
        native: NativeAPI(connection: connection, http: harness.client),
        canAcquire: true,
        mediaDirectory: mediaDirectory,
        library: library,
        songFiles: SongFiles(accountID: name, cachesDirectory: harness.cachesDirectory, supportDirectory: harness.supportDirectory, library: library),
        http: harness.client,
        clock: harness.clock
    )
    return (playback, StationsModel(playback: playback, clock: harness.clock), engine)
}

@Suite("StationsModel")
struct StationsModelTests {
    /// A station that ran out still pauses from its card while its songs play,
    /// and starts anew once the player is idle.
    @MainActor
    @Test func stationThatRanOutStillPausesFromItsCard() async throws {
        let startCount = Locked(0)
        let handler: @Sendable (StubRequest) -> StubResponse = { request in
            if request.path.hasSuffix("/api/v1/radio") {
                startCount.update { $0 += 1 }
                return radioStartReply(items: (1...5).map { radioItem("tr_s\($0)") })
            }
            if request.path.contains("/api/v1/radio/"), request.path.hasSuffix("/tracks") {
                return json("{\"items\":[]}")
            }
            if request.path.hasSuffix("/rest/getSong") {
                return restEnvelope(
                    "\"song\":{\"id\":\"tr_s1\",\"title\":\"Song\",\"contentType\":\"audio/flac\",\"suffix\":\"flac\",\"size\":12345,\"duration\":5,\"hearthsound\":{\"availability\":\"local\",\"inLibrary\":true}}"
                )
            }
            if request.path.hasSuffix("/rest/stream") {
                return StubResponse.data(
                    Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) }),
                    status: 200,
                    headers: ["Content-Type": "audio/flac"]
                )
            }
            return restEnvelope("")
        }
        let harness = try ScreensHarness(handler: handler)
        defer { harness.shutdown() }
        let (playback, stations, engine) = makeStations(harness, name: "stations-ran-out")
        let card = Station(seed: .track("tr_1"), title: "Test Radio")

        await stations.start(.track("tr_1"))
        await poll { engine.loadRecords.count == 1 }
        let token = try #require(engine.loadRecords.first).item.token
        engine.emit(.playing, token: token)
        await poll { playback.phase == .playing }
        await poll { playback.station?.isExhausted == true }
        #expect(playback.isStationPlaying)

        // The station ran out while its songs play: the card pauses the playing song.
        await stations.toggle(card)
        #expect(playback.isPlayRequested == false)
        #expect(stations.isActive(.track("tr_1")))

        // Once the player is idle, the card starts the station anew.
        playback.stop()
        #expect(playback.phase == .idle)
        #expect(stations.isActive(.track("tr_1")) == false)
        await stations.toggle(card)
        await poll { startCount.get() == 2 }
    }

    /// A refused start shows under its seed for five seconds and goes away on
    /// the clock; starting again clears it at once.
    @MainActor
    @Test func refusedStartShowsForFiveSeconds() async throws {
        let plan = Locked(ModelStationPlan())
        let handler: @Sendable (StubRequest) -> StubResponse = { request in
            if request.path.hasSuffix("/api/v1/radio") {
                let reply = plan.update { plan -> StubResponse in
                    plan.startCount += 1
                    return plan.startReply
                }
                return reply
            }
            return restEnvelope("")
        }
        let harness = try ScreensHarness(handler: handler)
        defer { harness.shutdown() }
        let (playback, stations, _) = makeStations(harness, name: "stations-refused")
        plan.update { plan in
            plan.startReply = json(
                "{\"type\":\"https://hearthsound.app/problems/radio-empty\",\"title\":\"No similar music\",\"status\":422,\"code\":\"radio-empty\"}",
                status: 422,
                headers: ["Content-Type": "application/problem+json"]
            )
        }

        await stations.start(.track("tr_1"))
        #expect(stations.starting == nil)
        #expect(stations.failures["tr_1"] == .invalid(detail: nil))
        #expect(playback.station == nil)

        harness.clock.advance(by: .seconds(StationsModel.failureDuration + 0.5))
        await poll { stations.failures["tr_1"] == nil }
    }

    /// A 401 while starting reports the sign-in need and leaves the failure mark.
    @MainActor
    @Test func unauthorizedReportsSignIn() async throws {
        let plan = Locked(ModelStationPlan())
        let handler: @Sendable (StubRequest) -> StubResponse = { request in
            if request.path.hasSuffix("/api/v1/radio") {
                return json(
                    "{\"type\":\"https://hearthsound.app/problems/unauthorized\",\"title\":\"Unauthorized\",\"status\":401,\"code\":\"unauthorized\"}",
                    status: 401,
                    headers: ["Content-Type": "application/problem+json"]
                )
            }
            return restEnvelope("")
        }
        _ = plan
        let harness = try ScreensHarness(handler: handler)
        defer { harness.shutdown() }
        let (_, stations, _) = makeStations(harness, name: "stations-401")
        let signIns = Locked(0)
        stations.onUnauthorized = { signIns.update { $0 += 1 } }

        await stations.start(.track("tr_1"))
        #expect(signIns.get() == 1)
        #expect(stations.failures["tr_1"] == .unauthorized)
        stations.stop()
        #expect(stations.failures.isEmpty)
    }
}

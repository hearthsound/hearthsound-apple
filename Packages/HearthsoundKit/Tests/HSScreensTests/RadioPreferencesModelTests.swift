// SPDX-License-Identifier: MPL-2.0
// RadioPreferencesModelTests: stored copy at launch, server reads, refused saves and late answers.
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

/// What the settings stub answers and was asked.
private final class PrefsPlan: @unchecked Sendable {
    var getReply: StubResponse = SettingsReply.make(autoplay: false, spacing: 4)
    var patchStatus = 200
    var gate: DispatchSemaphore?
    var getCount = 0
    var patchBodies: [[String: Any]] = []
}

/// Builds `/me/settings` answers.
private enum SettingsReply {
    /// A settings answer with the two radio keys and one ignored object value.
    static func make(autoplay: Bool, spacing: Int) -> StubResponse {
        let body = "{\"settings\":[{\"key\":\"privacy.now_playing_visible\",\"value\":true},"
            + "{\"key\":\"radio.autoplay\",\"value\":\(autoplay)},"
            + "{\"key\":\"radio.artist_spacing\",\"value\":\(spacing)},"
            + "{\"key\":\"library.save_folder\",\"value\":\"\"}]}"
        return StubResponse.data(Data(body.utf8), status: 200, headers: ["Content-Type": "application/json"])
    }
}

/// Builds a playback controller and radio preferences model over a stub handler.
///
/// - Parameters:
///   - harness: The screens harness.
///   - name: A name unique to this controller for its store folders.
///   - stored: A stored copy to write before the model is created.
/// - Returns: The controller, the model and the library store.
@MainActor
private func makePrefs(
    _ harness: ScreensHarness,
    name: String,
    stored: RadioPreferences? = nil
) async -> (PlaybackController, RadioPreferencesModel, LibraryStore) {
    let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
    let library = LibraryStore(
        accountID: name,
        supportDirectory: harness.supportDirectory,
        log: HSLog { _, _ in }
    )
    if let stored {
        await library.setSetting(stored, key: RadioPreferencesModel.settingKey)
    }
    let mediaDirectory = MediaDirectory(accountID: name, cachesDirectory: harness.cachesDirectory)
    try? mediaDirectory.prepare()
    let playback = PlaybackController(
        engine: FakeEngine(),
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
    let model = RadioPreferencesModel(
        playback: playback,
        library: library,
        native: NativeAPI(connection: connection, http: harness.client)
    )
    return (playback, model, library)
}

/// The handler serving `/me/settings`, stored songs and the stream.
private func prefsHandler(_ plan: Locked<PrefsPlan>) -> @Sendable (StubRequest) -> StubResponse {
    { request in
        if request.path.hasSuffix("/api/v1/me/settings") {
            if request.method == "PATCH" {
                let status = plan.update { plan -> Int in
                    if let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] {
                        plan.patchBodies.append(body)
                    }
                    return plan.patchStatus
                }
                if status == 200 {
                    return StubResponse.data(Data("{}".utf8), status: 200, headers: ["Content-Type": "application/json"])
                }
                let problem = "{\"type\":\"https://hearthsound.app/problems/internal\",\"title\":\"Error\","
                    + "\"status\":500,\"code\":\"internal\"}"
                return StubResponse.data(
                    Data(problem.utf8),
                    status: 500,
                    headers: ["Content-Type": "application/problem+json"]
                )
            }
            let (reply, gate) = plan.update { plan -> (StubResponse, DispatchSemaphore?) in
                plan.getCount += 1
                let gate = plan.gate
                plan.gate = nil
                return (plan.getReply, gate)
            }
            gate?.wait()
            return reply
        }
        if request.path.hasSuffix("/rest/getSong") {
            let id = request.formValues.first { $0.name == "id" }?.value ?? "tr_1"
            return restEnvelope(
                "\"song\":{\"id\":\"\(id)\",\"title\":\"Song\",\"contentType\":\"audio/flac\","
                    + "\"suffix\":\"flac\",\"size\":12345,\"duration\":5,"
                    + "\"hearthsound\":{\"availability\":\"local\",\"inLibrary\":true}}"
            )
        }
        if request.path.hasSuffix("/rest/stream") {
            return StubResponse.data(
                Data(repeating: 1, count: 1024),
                status: 200,
                headers: ["Content-Type": "audio/flac"]
            )
        }
        return restEnvelope("")
    }
}

@Suite("RadioPreferencesModel")
struct RadioPreferencesModelTests {
    /// The stored copy applies at launch, and a server read replaces it and is
    /// stored again.
    @MainActor
    @Test func appliesStoredCopyAndServerRead() async throws {
        let plan = Locked(PrefsPlan())
        plan.update { $0.getReply = SettingsReply.make(autoplay: false, spacing: 2) }
        let harness = try ScreensHarness(handler: prefsHandler(plan))
        defer { harness.shutdown() }
        let (playback, model, library) = await makePrefs(
            harness,
            name: "prefs-read",
            stored: RadioPreferences(isAutoplayOn: true, artistSpacing: 6)
        )
        #expect(playback.isAutoplayOn)
        #expect(model.artistSpacing == 6)

        await model.read()
        #expect(playback.isAutoplayOn == false)
        #expect(model.artistSpacing == 2)
        await poll {
            library.setting(RadioPreferences.self, key: RadioPreferencesModel.settingKey)
                == RadioPreferences(isAutoplayOn: false, artistSpacing: 2)
        }
    }

    /// A refused Autoplay save puts the old value back and marks the failure;
    /// the next try clears the mark at once.
    @MainActor
    @Test func refusedAutoplaySaveGoesBack() async throws {
        let plan = Locked(PrefsPlan())
        plan.update { $0.patchStatus = 500 }
        let harness = try ScreensHarness(handler: prefsHandler(plan))
        defer { harness.shutdown() }
        let (playback, model, _) = await makePrefs(harness, name: "prefs-autoplay")

        model.setAutoplay(true)
        #expect(playback.isAutoplayOn)
        await poll { model.autoplayFailed }
        #expect(playback.isAutoplayOn == false)
        await poll { plan.get().patchBodies.count == 1 }
        let first = try #require(plan.get().patchBodies.first)
        let settings = try #require(first["settings"] as? [String: Any])
        #expect(settings["radio.autoplay"] as? Bool == true)

        plan.update { $0.patchStatus = 200 }
        model.setAutoplay(true)
        #expect(model.autoplayFailed == false)
        #expect(playback.isAutoplayOn)
        await poll { plan.get().patchBodies.count == 2 }
        #expect(model.autoplayFailed == false)
        #expect(playback.isAutoplayOn)
    }

    /// A refused spacing save puts the old value back.
    @MainActor
    @Test func refusedSpacingSaveGoesBack() async throws {
        let plan = Locked(PrefsPlan())
        plan.update { $0.patchStatus = 500 }
        let harness = try ScreensHarness(handler: prefsHandler(plan))
        defer { harness.shutdown() }
        let (_, model, _) = await makePrefs(harness, name: "prefs-spacing", stored: RadioPreferences(artistSpacing: 4))

        model.setArtistSpacing(8)
        #expect(model.artistSpacing == 8)
        await poll { model.spacingFailed }
        #expect(model.artistSpacing == 4)
        let body = try #require(plan.get().patchBodies.first)
        let settings = try #require(body["settings"] as? [String: Any])
        #expect(settings["radio.artist_spacing"] as? Int == 8)
    }

    /// A read that finishes after a newer change does not undo it.
    @MainActor
    @Test func lateReadDoesNotUndoNewerChange() async throws {
        let plan = Locked(PrefsPlan())
        let gate = DispatchSemaphore(value: 0)
        plan.update { plan in
            plan.getReply = SettingsReply.make(autoplay: false, spacing: 2)
            plan.gate = gate
        }
        let harness = try ScreensHarness(handler: prefsHandler(plan))
        defer { harness.shutdown() }
        defer { gate.signal() }
        let (playback, model, _) = await makePrefs(harness, name: "prefs-late")

        let read = Task { await model.read() }
        await poll { plan.get().getCount == 1 }
        model.setArtistSpacing(7)
        model.setAutoplay(true)
        await poll { plan.get().patchBodies.count == 2 }
        gate.signal()
        await read.value

        #expect(model.artistSpacing == 7)
        #expect(playback.isAutoplayOn)
    }
}

// SPDX-License-Identifier: MPL-2.0
// PlaylistEditModelTests: rename, removal and reorder in one save; duplicates; outside changes.
import Foundation
import HSNativeAPI
import HSModel
import HSRestAPI
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// What the playlist edit stub answers and was asked.
private final class EditPlan: @unchecked Sendable {
    var liveIDs: [String] = []
    var reorderStatus = 204
    var updates: [[(name: String, value: String)]] = []
    var orders: [[Int]] = []
}

/// One queue item as the queue endpoint sends it.
private func editItem(_ id: String) -> String {
    "{\"id\":\"\(id)\",\"title\":\"Song \(id)\",\"artist\":\"Artist\",\"artistId\":\"ar_1\","
        + "\"album\":\"Album\",\"albumId\":\"al_1\",\"duration\":5,\"coverArt\":\"al_1\","
        + "\"availability\":\"local\",\"liked\":false,\"disliked\":false}"
}

private func editSong(_ id: String) -> Song {
    Song(id: id, title: "Song \(id)", artists: [], duration: 120, availability: .local)
}

private func editHandler(_ plan: Locked<EditPlan>) -> @Sendable (StubRequest) -> StubResponse {
    { request in
        switch request.path {
        case "/api/v1/library/queue":
            let ids = plan.get().liveIDs
            return json(
                "{\"source\":\"playlist:pl_1\",\"startIndex\":0,\"items\":["
                    + "\(ids.map(editItem).joined(separator: ","))]}"
            )
        case "/rest/updatePlaylist":
            plan.update { $0.updates.append(request.formValues) }
            return restEnvelope("")
        case "/api/v1/playlists/pl_1/order":
            let status = plan.update { plan -> Int in
                if let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                   let order = body["order"] as? [Int] {
                    plan.orders.append(order)
                }
                return plan.reorderStatus
            }
            if status == 204 {
                return StubResponse(status: 204, headers: [:], body: .data(Data()))
            }
            return json(
                "{\"type\":\"https://hearthsound.app/problems/internal\",\"title\":\"Error\",\"status\":500,\"code\":\"internal\"}",
                status: 500,
                headers: ["Content-Type": "application/problem+json"]
            )
        case "/rest/getPlaylists":
            return restEnvelope(
                "\"playlists\":{\"playlist\":[{\"id\":\"pl_1\",\"name\":\"Road\",\"songCount\":3,\"duration\":0,\"changed\":\"c2\",\"owner\":\"sam\",\"public\":false}]}"
            )
        case "/rest/hsGetAvailability":
            return restEnvelope("\"availabilities\":{\"availability\":[]}")
        default:
            return restEnvelope("")
        }
    }
}

/// Builds the actions and a playlist for the edit tests.
///
/// - Parameters:
///   - harness: The screens harness.
///   - name: A name unique to this test for its store folders.
/// - Returns: The actions and the playlist being edited.
@MainActor
private func makeEdit(_ harness: ScreensHarness, name: String) -> (PlaylistActions, Playlist) {
    let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
    let store = LibraryStore(
        accountID: name,
        supportDirectory: harness.supportDirectory,
        log: HSLog { _, _ in }
    )
    let native = NativeAPI(connection: connection, http: harness.client)
    let rest = RestClient(connection: connection, http: harness.client)
    let sync = LibrarySync(native: native, rest: rest, store: store, clock: harness.clock)
    let playlist = Playlist(id: "pl_1", name: "Road", owner: "sam")
    return (PlaylistActions(native: native, rest: rest, sync: sync), playlist)
}

@Suite("PlaylistEditModel")
struct PlaylistEditModelTests {
    /// A rename, a removal and a reorder go out as one update and one order.
    @MainActor
    @Test func renameRemovalAndReorderInOneSave() async throws {
        let plan = Locked(EditPlan())
        plan.update { $0.liveIDs = ["tr_a", "tr_b", "tr_c"] }
        let harness = try ScreensHarness(handler: editHandler(plan))
        defer { harness.shutdown() }
        let (actions, playlist) = makeEdit(harness, name: "edit-one")
        let model = actions.edit(playlist, songs: [editSong("tr_a"), editSong("tr_b"), editSong("tr_c")])

        model.name = "Trip"
        model.remove(rowID: 1)
        model.move(from: IndexSet(integer: 1), to: 0)
        #expect(model.rows.map(\.song.id) == ["tr_c", "tr_a"])
        let outcome = await model.save()
        #expect(outcome == .saved)

        let forms = try #require(plan.get().updates.first)
        #expect(forms.first { $0.name == "playlistId" }?.value == "pl_1")
        #expect(forms.first { $0.name == "name" }?.value == "Trip")
        #expect(forms.filter { $0.name == "songIndexToRemove" }.map(\.value) == ["1"])
        #expect(plan.get().orders == [[1, 0]])
    }

    /// A song that appears twice is removed by its own row.
    @MainActor
    @Test func duplicateSongRemovalUsesBasePosition() async throws {
        let plan = Locked(EditPlan())
        plan.update { $0.liveIDs = ["tr_a", "tr_a"] }
        let harness = try ScreensHarness(handler: editHandler(plan))
        defer { harness.shutdown() }
        let (actions, playlist) = makeEdit(harness, name: "edit-dup")
        let model = actions.edit(playlist, songs: [editSong("tr_a"), editSong("tr_a")])

        model.remove(rowID: 1)
        #expect(model.rows.map(\.id) == [0])
        let outcome = await model.save()
        #expect(outcome == .saved)
        let forms = try #require(plan.get().updates.first)
        #expect(forms.filter { $0.name == "songIndexToRemove" }.map(\.value) == ["1"])
        #expect(plan.get().orders.isEmpty)
    }

    /// When the playlist changed elsewhere, nothing is written.
    @MainActor
    @Test func changedElsewhereWritesNothing() async throws {
        let plan = Locked(EditPlan())
        plan.update { $0.liveIDs = ["tr_a", "tr_b", "tr_c", "tr_d"] }
        let harness = try ScreensHarness(handler: editHandler(plan))
        defer { harness.shutdown() }
        let (actions, playlist) = makeEdit(harness, name: "edit-outside")
        let model = actions.edit(playlist, songs: [editSong("tr_a"), editSong("tr_b"), editSong("tr_c")])

        model.name = "Trip"
        model.remove(rowID: 0)
        let outcome = await model.save()
        #expect(outcome == .changedElsewhere)
        #expect(plan.get().updates.isEmpty)
        #expect(plan.get().orders.isEmpty)
    }

    /// A failed reorder can be saved again without removing anything twice.
    @MainActor
    @Test func failedReorderCanBeRepeated() async throws {
        let plan = Locked(EditPlan())
        plan.update { plan in
            plan.liveIDs = ["tr_a", "tr_b", "tr_c"]
            plan.reorderStatus = 500
        }
        let harness = try ScreensHarness(handler: editHandler(plan))
        defer { harness.shutdown() }
        let (actions, playlist) = makeEdit(harness, name: "edit-retry")
        let model = actions.edit(playlist, songs: [editSong("tr_a"), editSong("tr_b"), editSong("tr_c")])

        model.name = "Trip"
        model.remove(rowID: 1)
        model.move(from: IndexSet(integer: 1), to: 0)
        let first = await model.save()
        if case .orderNotSaved = first {} else {
            Issue.record("expected the order alone to fail, got \(first)")
        }
        #expect(plan.get().updates.count == 1)

        // On the second try the server already holds the removal; only the order is sent.
        plan.update { $0.liveIDs = ["tr_a", "tr_c"]; $0.reorderStatus = 204 }
        let second = await model.save()
        #expect(second == .saved)
        #expect(plan.get().updates.count == 1)
        #expect(plan.get().orders.last == [1, 0])
    }
}

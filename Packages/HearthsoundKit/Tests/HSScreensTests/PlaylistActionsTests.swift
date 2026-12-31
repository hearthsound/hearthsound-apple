// SPDX-License-Identifier: MPL-2.0
// PlaylistActionsTests: half-made playlists, playlists deleted elsewhere, and late answers around a deletion.
import Foundation
import HSNativeAPI
import HSModel
import HSRestAPI
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// What the playlist server holds and was asked.
private final class PlaylistsPlan: @unchecked Sendable {
    /// The playlists the server lists.
    var ids = ["pl_1", "pl_2"]
    /// Whether adding a collection answers not found.
    var refusesCollections = false
    /// How long the next playlist list is on its way; used once.
    var listDelay: Duration = .zero
    var createCount = 0
    var collectionAdds = 0
}

/// The server's answer that a playlist does not exist.
private let missingPlaylist = json(
    #"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":70,"message":"Not found."}}}"#
)

/// Answers playlist requests from the plan.
private func playlistsHandler(_ plan: Locked<PlaylistsPlan>) -> @Sendable (StubRequest) -> StubResponse {
    { request in
        let id = request.formValues.first { $0.name == "id" || $0.name == "playlistId" }?.value ?? ""
        switch request.path {
        case "/rest/getPlaylists":
            let (ids, delay) = plan.update { plan -> ([String], Duration) in
                defer { plan.listDelay = .zero }
                return (plan.ids, plan.listDelay)
            }
            let rows = ids.map { id in
                "{\"id\":\"\(id)\",\"name\":\"\(id)\",\"songCount\":0,\"duration\":0,\"changed\":\"c1\",\"owner\":\"sam\"}"
            }
            let answer = "{\"subsonic-response\":{\"status\":\"ok\",\"playlists\":{\"playlist\":["
                + rows.joined(separator: ",") + "]}}}"
            return StubResponse(
                headers: ["Content-Type": "application/json"],
                body: .chunks([.init(Data(answer.utf8), delay: delay)])
            )
        case "/rest/createPlaylist":
            plan.update { plan in
                plan.createCount += 1
                plan.ids.append("pl_new")
            }
            return restEnvelope(#""playlist":{"id":"pl_new","name":"Road","songCount":0,"duration":0}"#)
        case "/rest/deletePlaylist":
            let existed = plan.update { plan -> Bool in
                let existed = plan.ids.contains(id)
                plan.ids.removeAll { $0 == id }
                return existed
            }
            return existed ? json(#"{"subsonic-response":{"status":"ok"}}"#) : missingPlaylist
        case "/rest/updatePlaylist":
            return plan.get().ids.contains(id) ? json(#"{"subsonic-response":{"status":"ok"}}"#) : missingPlaylist
        case let path where path.hasPrefix("/api/v1/playlists/") && path.hasSuffix("/tracks"):
            let refuses = plan.update { plan -> Bool in
                plan.collectionAdds += 1
                return plan.refusesCollections
            }
            guard refuses else {
                return json(#"{"added":3,"trackCount":3}"#)
            }
            return json(
                #"{"type":"about:blank","title":"Not found","status":404,"code":"not-found"}"#,
                status: 404,
                headers: ["Content-Type": "application/problem+json"]
            )
        case "/api/v1/library/queue":
            return json(#"{"source":"\#(request.queryValue("source") ?? "")","startIndex":0,"items":[]}"#)
        default:
            return json(#"{"items":[]}"#)
        }
    }
}

@Suite("PlaylistActions")
struct PlaylistActionsTests {
    /// Builds the actions, their sync and their store.
    ///
    /// - Parameters:
    ///   - harness: The screens harness.
    ///   - name: A name unique to the test for its store folders.
    /// - Returns: The actions, the sync and the store.
    @MainActor
    private func make(
        _ harness: ScreensHarness,
        name: String
    ) -> (actions: PlaylistActions, sync: LibrarySync, store: LibraryStore) {
        let connection = ServerConnection(address: harness.server.baseURL, apiKey: "k", clientName: "c")
        let store = LibraryStore(
            accountID: name,
            supportDirectory: harness.supportDirectory,
            log: HSLog { _, _ in }
        )
        let native = NativeAPI(connection: connection, http: harness.client)
        let rest = RestClient(connection: connection, http: harness.client)
        let sync = LibrarySync(native: native, rest: rest, store: store, clock: harness.clock)
        return (PlaylistActions(native: native, rest: rest, sync: sync), sync, store)
    }

    /// A playlist whose songs could not be added is reported with the playlist, so trying again fills that one.
    @MainActor
    @Test func failedCollectionReportsTheCreatedPlaylist() async throws {
        let plan = Locked(PlaylistsPlan())
        plan.update { $0.refusesCollections = true }
        let harness = try ScreensHarness(handler: playlistsHandler(plan))
        defer { harness.shutdown() }
        let (actions, _, store) = make(harness, name: "actions-half")
        defer { store.erase() }

        let outcome = await actions.create(name: "Road", adding: .collection(.artist("ar_1")))
        guard case .createdWithoutSongs(let playlist) = outcome else {
            Issue.record("expected a playlist without songs, got \(outcome)")
            return
        }
        #expect(playlist.id == "pl_new")
        #expect(await actions.add(.collection(.artist("ar_1")), to: playlist.id) == .additionNotFound)
        plan.update { $0.refusesCollections = false }
        #expect(await actions.add(.collection(.artist("ar_1")), to: playlist.id) == nil)
        #expect(plan.get().createCount == 1)
        #expect(plan.get().collectionAdds == 3)
    }

    /// Adding to a playlist that was deleted elsewhere says so and takes it out of the stored list.
    @MainActor
    @Test func addingToADeletedPlaylistRemovesIt() async throws {
        let plan = Locked(PlaylistsPlan())
        let harness = try ScreensHarness(handler: playlistsHandler(plan))
        defer { harness.shutdown() }
        let (actions, sync, store) = make(harness, name: "actions-gone")
        defer { store.erase() }
        #expect(await sync.refresh(.playlists) == nil)
        plan.update { $0.ids = ["pl_2"] }

        let song = Song(id: "tr_a", title: "A", availability: .local)
        #expect(await actions.add(.song(song), to: "pl_1") == .playlistGone)
        #expect(store.storedPlaylists()?.map(\.id) == ["pl_2"])
    }

    /// Deleting a playlist that is already gone succeeds, as the listener wanted it gone.
    @MainActor
    @Test func deletingAMissingPlaylistSucceeds() async throws {
        let plan = Locked(PlaylistsPlan())
        let harness = try ScreensHarness(handler: playlistsHandler(plan))
        defer { harness.shutdown() }
        let (actions, sync, store) = make(harness, name: "actions-twice")
        defer { store.erase() }
        #expect(await sync.refresh(.playlists) == nil)
        plan.update { $0.ids = ["pl_2"] }

        #expect(await actions.delete(Playlist(id: "pl_1", name: "pl_1")) == nil)
        await poll { store.storedPlaylists()?.map(\.id) == ["pl_2"] }
        #expect(store.storedPlaylists()?.map(\.id) == ["pl_2"])
    }

    /// A playlist list that was asked for before a deletion and arrives after it does not bring the playlist back.
    @MainActor
    @Test func lateListDoesNotBringADeletedPlaylistBack() async throws {
        let plan = Locked(PlaylistsPlan())
        let harness = try ScreensHarness(handler: playlistsHandler(plan))
        defer { harness.shutdown() }
        let (actions, sync, store) = make(harness, name: "actions-late")
        defer { store.erase() }
        #expect(await sync.refresh(.playlists) == nil)
        plan.update { $0.listDelay = .milliseconds(500) }

        let late = Task { await sync.refreshPlaylist("pl_2") }
        await poll { harness.server.requests.filter { $0.path == "/rest/getPlaylists" }.count == 2 }
        #expect(await actions.delete(Playlist(id: "pl_1", name: "pl_1")) == nil)
        #expect(await late.value == nil)
        #expect(store.storedPlaylists()?.map(\.id) == ["pl_2"])
    }
}

// SPDX-License-Identifier: MPL-2.0
// HomeModelTests: Home refreshes cover every shown shelf and keep failure state.
import Foundation
import HSModel
import HSNativeAPI
import HSRestAPI
import HSScreens
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// A quiet log for tests.
private func quietLog() -> HSLog {
    HSLog { _, _ in }
}

@Suite("HomeModel")
struct HomeModelTests {
    /// The refresh covers recently played, generated playlists, liked songs
    /// and, when asked, the random shelves; a failed shelf is recorded so the
    /// failure view and a later retry see it.
    @MainActor
    @Test func refreshCoversEveryShownShelfAndRecordsFailures() async throws {
        let harness = try ScreensHarness { _ in json("{}", status: 500) }
        defer { harness.shutdown() }

        let store = LibraryStore(
            accountID: "acct-home",
            supportDirectory: harness.supportDirectory,
            log: quietLog()
        )
        defer { store.erase() }
        await store.setSetting(HomeLayout(hidden: []), key: "home")
        let connection = ServerConnection(
            address: harness.server.baseURL,
            apiKey: "k",
            clientName: "hearthsound-ios-test"
        )
        let sync = LibrarySync(
            native: NativeAPI(connection: connection, http: harness.client),
            rest: RestClient(connection: connection, http: harness.client),
            store: store,
            clock: harness.clock
        )
        let home = HomeModel(store: store, sync: sync, clock: harness.clock)
        defer { home.stop() }

        // Without random sections: recent, playlists and liked songs refresh.
        await home.refresh(includingRandom: false)
        #expect(harness.server.requests.contains { $0.path == "/api/v1/me/recently-played" })
        #expect(harness.server.requests.contains { $0.path == "/rest/getPlaylists" })
        #expect(harness.server.requests.contains {
            $0.path == "/api/v1/library/queue" && $0.queryValue("source") == "liked"
        })
        #expect(!harness.server.requests.contains { $0.path == "/rest/getRandomSongs" })
        #expect(!harness.server.requests.contains {
            $0.path == "/rest/getAlbumList2" &&
                $0.formValues.contains { $0.name == "type" && $0.value == "random" }
        })
        #expect(home.failed.contains(.recentlyPlayed))
        #expect(home.failed.contains(.generatedPlaylists))
        #expect(home.failed.contains(.likedSongs))
        #expect(!home.failed.contains(.randomSongs))

        // With random sections: both random draws refresh too.
        await home.refresh(includingRandom: true)
        #expect(harness.server.requests.contains { $0.path == "/rest/getRandomSongs" })
        #expect(harness.server.requests.contains {
            $0.path == "/rest/getAlbumList2" &&
                $0.formValues.contains { $0.name == "type" && $0.value == "random" }
        })
        #expect(home.failed.contains(.randomAlbums))
        #expect(home.failed.contains(.randomSongs))
    }
}

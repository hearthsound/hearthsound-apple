// SPDX-License-Identifier: MPL-2.0
// LibraryStoreTests: library persistence, order, observations, recovery, erasure,
// player settings and pending plays.
import Foundation
import HSModel
import HSStore
import HSTestSupport
import HSTransport
import Testing

/// Creates a fresh temporary support directory for a test.
private func makeSupportDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("hs-library-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A quiet log for tests.
private func quietLog() -> HSLog {
    HSLog { _, _ in }
}

/// Polls a condition with a real-time timeout.
private func poll(timeout: TimeInterval = 20, until condition: @escaping () -> Bool) async {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(timeout))
    while clock.now < deadline {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// Collects the values a stream yields.
private final class StreamRecorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    private var task: Task<Void, Never>?

    /// Starts consuming the stream.
    init(_ stream: AsyncStream<Value>) {
        task = Task { [weak self] in
            for await value in stream {
                guard let self else { return }
                self.lock.withLock { self.values.append(value) }
            }
        }
    }

    /// The values received so far.
    var snapshot: [Value] {
        lock.withLock { values }
    }

    /// Stops consuming.
    func cancel() {
        task?.cancel()
    }
}

/// A playlist for tests.
private func playlist(_ id: String, name: String? = nil, changed: String = "c1") -> Playlist {
    Playlist(id: id, name: name ?? id, songCount: 2, duration: 240, changed: changed)
}

/// A song for tests.
private func song(_ id: String, title: String? = nil, availability: Availability = .local) -> Song {
    Song(
        id: id,
        title: title ?? id,
        artists: [ArtistCredit(id: "ar_1", name: "Artist")],
        albumID: "al_1",
        albumTitle: "Album",
        duration: 180,
        availability: availability,
        inLibrary: true,
        isExplicit: false,
        hasImage: true
    )
}

@Suite("LibraryStore")
struct LibraryStoreTests {
    /// Checks list round trips, order, revisions and the never-read versus
    /// empty distinction.
    @Test func roundTripAndOrder() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(
            accountID: "acct-1",
            supportDirectory: directory,
            log: quietLog()
        )
        defer { store.erase() }

        // Never read reads nil.
        #expect(store.songs(in: .liked) == nil)
        #expect(store.revision(of: .liked) == nil)
        let playlistStream = StreamRecorder(store.playlists())
        defer { playlistStream.cancel() }
        await poll { !playlistStream.snapshot.isEmpty }
        #expect(playlistStream.snapshot.first == .some(nil))

        // Playlists keep their order and mark the list as read.
        let p1 = playlist("pl_1", name: "First", changed: "2026-01-01T00:00:00Z")
        let p2 = playlist("pl_2", name: "Second", changed: "2026-01-02T00:00:00Z")
        await store.replacePlaylists([p2, p1])
        await poll { playlistStream.snapshot.last == .some([p2, p1]) }

        // Albums keep their order, edition, sort name and artist ids.
        let album = Album(
            id: "al_1",
            title: "Record",
            artistLine: "Band",
            edition: "Deluxe",
            year: 2001,
            sortName: "Record",
            artistIDs: ["ar_1", "ar_2"]
        )
        let albumStream = StreamRecorder(store.albums(byArtist: nil))
        defer { albumStream.cancel() }
        await poll { !albumStream.snapshot.isEmpty }
        #expect(albumStream.snapshot.first == .some(nil))
        await store.replaceAlbums([album])
        await poll { albumStream.snapshot.last == .some([album]) }
        let filtered = StreamRecorder(store.albums(byArtist: "ar_2"))
        defer { filtered.cancel() }
        await poll { !filtered.snapshot.isEmpty }
        await poll { filtered.snapshot.last == .some([album]) }

        // Artists keep their index titles.
        let artist = Artist(id: "ar_1", name: "Band", indexTitle: "B")
        let artistStream = StreamRecorder(store.artists())
        defer { artistStream.cancel() }
        await poll { !artistStream.snapshot.isEmpty }
        #expect(artistStream.snapshot.first == .some(nil))
        await store.replaceArtists([artist])
        await poll { artistStream.snapshot.last == .some([artist]) }
        #expect(store.songs(in: .liked) == nil)

        // Recent items keep their play times.
        let playedAt = Date(timeIntervalSince1970: 1_700_000_000.5)
        let recent = RecentItem(
            kind: .album,
            itemID: "al_1",
            title: "Record",
            subtitle: "Band",
            playedAt: playedAt
        )
        await store.replaceRecent([recent])
        let recentStream = StreamRecorder(store.recentItems())
        defer { recentStream.cancel() }
        await poll { !recentStream.snapshot.isEmpty }
        await poll { recentStream.snapshot.last == .some([recent]) }

        // Songs keep their order and revision; an empty list is not nil.
        let s1 = song("tr_1")
        let s2 = song("tr_2", title: "Two", availability: .remote)
        let songList = StreamRecorder(store.songStream(in: .playlist("pl_1")))
        defer { songList.cancel() }
        await poll { !songList.snapshot.isEmpty }
        #expect(songList.snapshot.first == .some(nil))
        await store.replaceSongs([s2, s1], in: .playlist("pl_1"), revision: "rev-1")
        #expect(store.songs(in: .playlist("pl_1")) == [s2, s1])
        #expect(store.revision(of: .playlist("pl_1")) == "rev-1")
        await poll { songList.snapshot.last == .some([s2, s1]) }

        await store.replaceSongs([], in: .liked, revision: nil)
        #expect(store.songs(in: .liked) == [])
        #expect(store.revision(of: .liked) == nil)

        // A stored copy of a song is kept when another list still uses it.
        await store.replaceSongs([s1], in: .playlist("pl_2"), revision: "rev-2")
        await store.replaceSongs([song("tr_3")], in: .playlist("pl_1"), revision: "rev-3")
        #expect(store.songs(in: .playlist("pl_2")) == [s1])
        #expect(store.songs(in: .playlist("pl_1"))?.map(\.id) == ["tr_3"])
    }

    /// Checks that removing a playlist removes its song list but keeps the
    /// songs other lists still use, and that availability updates reach songs.
    @Test func removedPlaylistDropsItsSongs() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        let p1 = playlist("pl_1")
        let shared = song("tr_shared")
        let only = song("tr_only")
        await store.replacePlaylists([p1])
        await store.replaceSongs([shared, only], in: .playlist("pl_1"), revision: "c1")
        await store.replaceSongs([shared], in: .liked, revision: nil)

        await store.replacePlaylists([])
        #expect(store.songs(in: .playlist("pl_1")) == nil)
        #expect(store.songs(in: .liked) == [shared])

        await store.setAvailability(.local, songID: "tr_shared")
        #expect(store.songs(in: .liked)?.first?.availability == .local)
        await store.setAvailability(.unavailable, songID: "tr_shared")
        #expect(store.songs(in: .liked)?.first?.availability == .unavailable)
    }

    /// Checks that another account's store sees nothing from this one.
    @Test func secondAccountSeesNothing() async throws {
        let directory = try makeSupportDirectory()
        let first = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        let second = LibraryStore(accountID: "acct-2", supportDirectory: directory, log: quietLog())
        defer {
            first.erase()
            second.erase()
        }

        await first.replacePlaylists([playlist("pl_1")])
        await first.replaceSongs([song("tr_1")], in: .playlist("pl_1"), revision: "c1")
        #expect(first.songs(in: .playlist("pl_1")) != nil)
        #expect(second.songs(in: .playlist("pl_1")) == nil)
        let stream = StreamRecorder(second.playlists())
        defer { stream.cancel() }
        await poll { !stream.snapshot.isEmpty }
        #expect(stream.snapshot.first == .some(nil))
    }

    /// Checks that a damaged database is replaced by a fresh one.
    @Test func damagedFileIsRecreated() async throws {
        let directory = try makeSupportDirectory()
        let accountID = "acct-1"
        do {
            let store = LibraryStore(accountID: accountID, supportDirectory: directory, log: quietLog())
            await store.replacePlaylists([playlist("pl_1")])
            await store.replaceSongs([song("tr_1")], in: .playlist("pl_1"), revision: "c1")
        }
        let accountDirectory = directory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(accountID, isDirectory: true)
        let fileURL = accountDirectory.appendingPathComponent("library.sqlite")
        try Data("this is not a sqlite database".utf8).write(to: fileURL)
        let otherFile = accountDirectory.appendingPathComponent("other.txt")
        try Data("keep".utf8).write(to: otherFile)

        let recreated = LibraryStore(accountID: accountID, supportDirectory: directory, log: quietLog())
        defer { recreated.erase() }
        #expect(FileManager.default.fileExists(atPath: otherFile.path))
        #expect(recreated.songs(in: .playlist("pl_1")) == nil)
        await recreated.replacePlaylists([playlist("pl_2")])
        let stream = StreamRecorder(recreated.playlists())
        defer { stream.cancel() }
        await poll { stream.snapshot.last == .some([playlist("pl_2")]) }
    }

    /// Checks that erase removes the account folder and stops serving data.
    @Test func eraseRemovesFolderAndData() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        await store.replacePlaylists([playlist("pl_1")])
        await store.replaceSongs([song("tr_1")], in: .playlist("pl_1"), revision: "c1")
        let accountDirectory = directory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent("acct-1", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: accountDirectory.path))

        store.erase()
        #expect(!FileManager.default.fileExists(atPath: accountDirectory.path))
        #expect(store.songs(in: .playlist("pl_1")) == nil)
        await store.replacePlaylists([playlist("pl_2")])
        #expect(!FileManager.default.fileExists(atPath: accountDirectory.path))
    }

    /// Checks player settings survive and pending plays keep order and attempts.
    @Test func settingsAndPendingPlays() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }

        #expect(store.playerSettings() == PlayerSettings())
        let settings = PlayerSettings(isShuffled: true, repeatMode: .all)
        await store.setPlayerSettings(settings)
        #expect(store.playerSettings() == settings)

        let older = PendingPlay(
            id: "play-1",
            songID: "tr_1",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let newer = PendingPlay(
            id: "play-2",
            songID: "tr_2",
            startedAt: Date(timeIntervalSince1970: 1_700_000_010)
        )
        await store.addPlay(newer)
        await store.addPlay(older)
        #expect(store.pendingPlays() == [older, newer])

        await store.countAttempt(id: "play-1")
        await store.countAttempt(id: "play-1")
        #expect(store.pendingPlays().first?.attempts == 2)

        await store.removePlay(id: "play-1")
        #expect(store.pendingPlays() == [newer])
    }
    /// Pending likes change the stored Liked Songs list when a list is stored or replaced.
    @Test func pendingLikeChangesStoredLikedList() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }
        let song1 = Song(
            id: "tr_1",
            title: "One",
            artists: [],
            duration: 120,
            availability: .local,
            inLibrary: true,
            hasImage: true
        )
        let song2 = Song(
            id: "tr_2",
            title: "Two",
            artists: [],
            duration: 120,
            availability: .local,
            inLibrary: true,
            hasImage: true
        )
        await store.replaceSongs([song1], in: .liked, revision: nil, keepsDetails: true)
        await store.replaceSongs([song2], in: .album("al_1"), revision: nil, keepsDetails: true)
        try await store.savePending(PendingChange(
            entityID: "tr_2",
            aspect: "like",
            value: "like",
            previous: "none",
            changedAt: 1
        ))
        await store.replaceSongs([song1], in: .liked, revision: nil, keepsDetails: true)
        #expect(store.songs(in: .liked)?.map(\.id) == ["tr_2", "tr_1"])

        try await store.removePending(entityID: "tr_2", aspect: "like", changedAt: 1)
        try await store.savePending(PendingChange(
            entityID: "tr_2",
            aspect: "like",
            value: "none",
            previous: "like",
            changedAt: 2
        ))
        await store.replaceSongs([song2, song1], in: .liked, revision: nil, keepsDetails: true)
        #expect(store.songs(in: .liked)?.map(\.id) == ["tr_1"])
    }

    /// Pending picks keep their order and only the newest twenty stay.
    @Test func pendingPicksKeepNewestTwenty() async throws {
        let directory = try makeSupportDirectory()
        let store = LibraryStore(accountID: "acct-1", supportDirectory: directory, log: quietLog())
        defer { store.erase() }
        for index in 1...22 {
            try await store.savePendingPick(source: "album:al_\(index)")
        }
        let picks = try store.pendingPicks()
        #expect(picks.count == 20)
        #expect(picks.first?.source == "album:al_3")
        #expect(picks.last?.source == "album:al_22")
        try await store.removePendingPick(id: picks[0].id)
        #expect((try store.pendingPicks()).first?.source == "album:al_4")
    }

}

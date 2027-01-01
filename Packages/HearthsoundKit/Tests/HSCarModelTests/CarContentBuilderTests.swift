// SPDX-License-Identifier: MPL-2.0
// CarContentBuilderTests: row limits, letter groups, song row states and empty states.
import Foundation
import HSCarModel
import HSModel
import HSPlayback
import HSScreens
import Testing

/// The standard car limits used by tests.
private let limits = CarLimits(maximumItemCount: 12, maximumSectionCount: 12)

/// A song for tests.
private func song(
    _ id: String,
    title: String? = nil,
    availability: Availability = .local,
    albumID: String? = "al_1",
    hasImage: Bool = true,
    artist: String = "Artist"
) -> Song {
    Song(
        id: id,
        title: title ?? "Song \(id)",
        artists: artist.isEmpty ? [] : [ArtistCredit(id: "ar_1", name: artist)],
        albumID: albumID,
        albumTitle: albumID == nil ? nil : "Album",
        duration: 180,
        availability: availability,
        inLibrary: true,
        isExplicit: false,
        hasImage: hasImage
    )
}

/// A playlist for tests.
private func playlist(_ id: String, name: String? = nil, count: Int = 3) -> Playlist {
    Playlist(id: id, name: name ?? "Playlist \(id)", songCount: count, duration: 300, changed: "c")
}

/// An artist for tests.
private func artist(_ id: String, name: String? = nil, indexTitle: String = "A") -> Artist {
    Artist(id: id, name: name ?? "Artist \(id)", indexTitle: indexTitle)
}

/// An album for tests.
private func album(_ id: String, title: String? = nil, sortName: String? = nil, artistLine: String = "Band") -> Album {
    Album(
        id: id,
        title: title ?? "Album \(id)",
        artistLine: artistLine,
        edition: nil,
        year: 2001,
        sortName: sortName ?? title ?? "Album \(id)",
        artistIDs: ["ar_1"]
    )
}

/// All rows of section content.
private func rows(_ content: CarContent) -> [CarContent.Row] {
    if case .sections(let sections) = content.state {
        return sections.flatMap(\.rows)
    }
    return []
}

/// The letter ranges of letter-group rows.
private func ranges(_ content: CarContent) -> [ClosedRange<Int>] {
    rows(content).compactMap { row in
        if case .open(.artists(let range)) = row.action { return range }
        if case .open(.albums(let range)) = row.action { return range }
        return nil
    }
}

@Suite("CarContentBuilder")
struct CarContentBuilderTests {
    /// Checks the twelve-row limit for every list screen, including Up Next.
    @Test func twelveRowLimitForEachScreen() {
        let twelve = CarLimits(maximumItemCount: 12, maximumSectionCount: 12)
        let recent = (0..<20).map { index in
            RecentItem(
                kind: .album,
                itemID: "al_\(index)",
                title: "Album \(index)",
                subtitle: "Band",
                playedAt: Date(timeIntervalSince1970: TimeInterval(20 - index))
            )
        }
        #expect(rows(CarContentBuilder.home(recent, limits: twelve)).count == 12)

        let manyPlaylists = (0..<20).map { playlist("pl_\($0)") }
        #expect(rows(CarContentBuilder.playlists(manyPlaylists, limits: twelve)).count == 12)

        let manyArtists = (0..<20).map { artist("ar_\($0)", indexTitle: "A") }
        #expect(rows(CarContentBuilder.artists(manyArtists, letters: nil, limits: twelve)).count == 12)

        let manyAlbums = (0..<20).map { album("al_\($0)") }
        #expect(rows(CarContentBuilder.albums(manyAlbums, letters: nil, limits: twelve)).count == 12)

        let artistScreen = CarContentBuilder.artist(
            artist("ar_1"),
            albums: (0..<20).map { album("al_\($0)") },
            limits: twelve
        )
        let artistRows = rows(artistScreen)
        #expect(artistRows.count == 12)
        #expect(artistRows.first?.title == .allSongs)

        let manySongs = (0..<20).map { song("tr_\($0)") }
        let liked = CarContentBuilder.songs(
            .liked,
            songs: manySongs,
            playback: CarPlaybackState(),
            limits: twelve
        )
        let likedRows = rows(liked)
        #expect(likedRows.count == 12)
        #expect(likedRows.first?.action == .shuffle)

        let artistSongs = CarContentBuilder.songs(
            .artist("ar_1"),
            songs: manySongs,
            playback: CarPlaybackState(),
            limits: twelve
        )
        let artistSongRows = rows(artistSongs)
        #expect(artistSongRows.count == 12)
        #expect(artistSongRows.first?.action != .shuffle)

        // The queue shows only the first following songs that fit the car's list.
        let queue = CarContentBuilder.queue(
            playback: CarPlaybackState(
                queue: manySongs,
                currentIndex: 0,
                currentSongID: manySongs[0].id
            ),
            limits: twelve
        )
        #expect(rows(queue).count == 12)
        let actions = rows(queue).compactMap { row -> Int? in
            if case .queueIndex(let index) = row.action { return index }
            return nil
        }
        #expect(actions == Array(1..<13))
    }

    /// Checks letter groups cover every artist and album exactly once and that
    /// an over-long group shows only the first rows that fit.
    @Test func letterGroupsCoverEveryItemOnce() {
        let letters = ["A", "B", "C", "D", "E", "F"]
        let artists = letters.enumerated().flatMap { letterIndex, letter in
            (0..<2).map { artist("ar_\(letterIndex)_\($0)", indexTitle: letter) }
        }
        let fourRows = CarLimits(maximumItemCount: 4, maximumSectionCount: 4)
        let grouped = CarContentBuilder.artists(artists, letters: nil, limits: fourRows)
        let groupRows = rows(grouped)
        #expect(groupRows.count <= 4)
        #expect(!groupRows.isEmpty)
        let ranges = ranges(grouped)
        #expect(ranges.count == groupRows.count)
        // Ranges are ordered, contiguous and cover every letter.
        for (left, right) in zip(ranges, ranges.dropFirst()) {
            #expect(left.upperBound < right.lowerBound)
        }
        #expect(ranges.first?.lowerBound == CarContentBuilder.letterValue("A"))
        #expect(ranges.last?.upperBound == CarContentBuilder.letterValue("F"))

        // Opening each group shows its items, and together they cover every item once.
        var seen: [String] = []
        for range in ranges {
            let group = CarContentBuilder.artists(
                artists,
                letters: range,
                limits: CarLimits(maximumItemCount: 100, maximumSectionCount: 100)
            )
            #expect(!rows(group).isEmpty)
            seen.append(contentsOf: rows(group).map(\.id))
        }
        #expect(seen.count == artists.count)
        #expect(Set(seen).count == artists.count)
        #expect(Set(seen) == Set(artists.map { "artist:\($0.id)" }))

        // A group that is still too long shows the first rows that fit.
        let crowded = (0..<15).map { artist("crowd_\($0)", indexTitle: "A") }
        let crowdedGroup = CarContentBuilder.artists(
            crowded,
            letters: CarContentBuilder.letterValue("A")...CarContentBuilder.letterValue("A"),
            limits: limits
        )
        #expect(rows(crowdedGroup).count == 12)
        #expect(rows(crowdedGroup).first?.id == "artist:crowd_0")

        // Albums group by the first letter of their sort name.
        let albums = ["Alpha", "Aurora", "Beta", "29", "Bravo"].enumerated().map { index, title in
            album("al_\(index)", title: title, sortName: title)
        }
        let albumGroups = CarContentBuilder.albums(albums, letters: nil, limits: fourRows)
        var albumSeen: [String] = []
        for row in rows(albumGroups) {
            guard case .open(.albums(let range)) = row.action else { continue }
            let group = CarContentBuilder.albums(
                albums,
                letters: range,
                limits: CarLimits(maximumItemCount: 100, maximumSectionCount: 100)
            )
            albumSeen.append(contentsOf: rows(group).map(\.id))
        }
        #expect(Set(albumSeen) == Set(albums.map { "album:\($0.id)" }))
        #expect(albumSeen.count == albums.count)
        #expect(CarContentBuilder.albumLetter(album("x", title: "29", sortName: "29")) == "#")
        let unsorted = Album(id: "x", title: "Any", artistLine: "Band", sortName: nil)
        #expect(CarContentBuilder.albumLetter(unsorted) == "#")
        #expect(CarContentBuilder.albumLetter(album("x", title: "band", sortName: "band")) == "B")
        #expect(CarContentBuilder.letterValue("#") < CarContentBuilder.letterValue("A"))
    }

    /// Checks stored, remote, forbidden, playing, fetching and failed song rows.
    @Test func songRowStates() {
        let stored = song("tr_stored", availability: .local)
        let remote = song("tr_remote", availability: .remote)
        let playing = song("tr_playing", availability: .local)
        let fetchingID = "tr_fetch"
        let failedID = "tr_fail"
        let searching = Acquisition(id: "ac_1", targetID: fetchingID, state: .downloading, percent: 40)
        let songs = [
            stored,
            remote,
            playing,
            song(fetchingID, availability: .remote),
            song(failedID, availability: .remote),
        ]
        let playback = CarPlaybackState(
            queue: [playing],
            currentIndex: 0,
            currentSongID: playing.id,
            pendingPick: PendingPick(songID: fetchingID, state: .waiting(searching))
        )
        let content = CarContentBuilder.songs(
            .liked,
            songs: songs,
            playback: playback,
            limits: limits,
            canPlay: { _ in true }
        )
        let songRows = rows(content)
        #expect(songRows.first?.action == .shuffle)
        // Stored: no cloud, enabled, detail is the artist line.
        #expect(songRows[1].isCloud == false)
        #expect(songRows[1].isEnabled)
        #expect(songRows[1].detail == .literal("Artist"))
        #expect(songRows[1].isPlaying == false)
        #expect(songRows[1].action == .play(startIndex: 0))
        // Remote: cloud accessory, enabled while the account may acquire.
        #expect(songRows[2].isCloud)
        #expect(songRows[2].isEnabled)
        // Playing row.
        #expect(songRows[3].isPlaying)
        // Fetching pick: detail shows the acquisition status.
        #expect(songRows[4].isCloud)
        #expect(songRows[4].detail == .status(.downloading(percent: 40)))
        // Failed pick: detail shows the failure.
        let failedContent = CarContentBuilder.songs(
            .liked,
            songs: songs,
            playback: CarPlaybackState(
                queue: [playing],
                currentIndex: 0,
                currentSongID: playing.id,
                pendingPick: PendingPick(
                    songID: failedID,
                    state: .failed(.acquisition(reason: .noCandidates, detail: nil))
                )
            ),
            limits: limits,
            canPlay: { _ in true }
        )
        #expect(rows(failedContent)[5].detail == .status(.acquisitionFailed(reason: .noCandidates)))

        // Without the acquire permission remote rows are disabled, stored rows stay enabled.
        let forbidden = CarContentBuilder.songs(
            .playlist("pl_1"),
            songs: [stored, remote],
            playback: CarPlaybackState(),
            limits: limits
        )
        let forbiddenRows = rows(forbidden)
        #expect(forbiddenRows[1].isEnabled)
        #expect(!forbiddenRows[2].isEnabled)
        #expect(forbiddenRows[2].isCloud)

        // Artwork uses the album id, or the song id without an album.
        #expect(songRows[1].artwork == .remote(id: "al_1", placeholder: "music.note"))
        let noAlbum = CarContentBuilder.songs(
            .liked,
            songs: [song("tr_own", albumID: nil)],
            playback: CarPlaybackState(),
            limits: limits
        )
        #expect(rows(noAlbum)[1].artwork == .remote(id: "tr_own", placeholder: "music.note"))
        let noImage = CarContentBuilder.songs(
            .liked,
            songs: [song("tr_plain", hasImage: false)],
            playback: CarPlaybackState(),
            limits: limits
        )
        #expect(rows(noImage)[1].artwork == .symbol("music.note"))
    }

    /// Checks that a list never read yields loading while a read-empty list
    /// yields its empty message.
    @Test func neverReadVersusEmpty() {
        #expect(CarContentBuilder.home(nil, limits: limits).state == .loading)
        #expect(CarContentBuilder.home([], limits: limits).state == .empty(.nothingPlayedYet))
        #expect(CarContentBuilder.playlists(nil, limits: limits).state == .loading)
        #expect(CarContentBuilder.playlists([], limits: limits).state == .empty(.noPlaylists))
        #expect(CarContentBuilder.artists(nil, letters: nil, limits: limits).state == .loading)
        #expect(CarContentBuilder.artists([], letters: nil, limits: limits).state == .empty(.noArtists))
        #expect(CarContentBuilder.albums(nil, letters: nil, limits: limits).state == .loading)
        #expect(CarContentBuilder.albums([], letters: nil, limits: limits).state == .empty(.noAlbums))
        #expect(
            CarContentBuilder.songs(.liked, songs: nil, playback: CarPlaybackState(), limits: limits).state
                == .loading
        )
        #expect(
            CarContentBuilder.songs(.liked, songs: [], playback: CarPlaybackState(), limits: limits).state
                == .empty(.noSongs)
        )
        // The artist screen shows its All Songs row immediately.
        let artistContent = CarContentBuilder.artist(artist("ar_1"), albums: nil, limits: limits)
        #expect(rows(artistContent).map(\.title) == [.allSongs])
        // An empty queue has nothing to show.
        #expect(
            CarContentBuilder.queue(playback: CarPlaybackState(), limits: limits).state
                == .empty(.noSongs)
        )
    }

    /// Checks home rows sort newest first and open the right screens.
    @Test func homeRowsAndPlaylistDetails() {
        let items: [RecentItem] = [
            RecentItem(
                kind: .album,
                itemID: "al_old",
                title: "Old",
                subtitle: "Band",
                playedAt: Date(timeIntervalSince1970: 100)
            ),
            RecentItem(
                kind: .playlist,
                itemID: "pl_1",
                title: "Mix",
                subtitle: "",
                playedAt: Date(timeIntervalSince1970: 200)
            ),
            RecentItem(
                kind: .artist,
                itemID: "ar_1",
                title: "Singer",
                subtitle: "",
                playedAt: Date(timeIntervalSince1970: 300)
            ),
        ]
        let homeRows = rows(CarContentBuilder.home(items, limits: limits))
        #expect(homeRows.map(\.id) == [
            "recent:artist:ar_1",
            "recent:playlist:pl_1",
            "recent:album:al_old",
        ])
        #expect(homeRows[0].action == .open(.artist(Artist(id: "ar_1", name: "Singer", indexTitle: "#"))))
        #expect(homeRows[1].action == .open(.songs(.playlist("pl_1"), title: "Mix")))
        #expect(homeRows[2].action == .open(.songs(.album("al_old"), title: "Old")))
        #expect(homeRows[2].detail == .literal("Band"))
        #expect(homeRows[1].detail == nil)

        let playlistRows = rows(CarContentBuilder.playlists([playlist("pl_1", name: "Mix", count: 7)], limits: limits))
        #expect(playlistRows.first?.detail == .songCount(7))
        #expect(playlistRows.first?.action == .open(.songs(.playlist("pl_1"), title: "Mix")))
        let editableBlock = playlistRows.map(\.opensList)
        #expect(editableBlock == [true])
    }

    /// Stations never appear on the car's Home, and a history of stations alone
    /// says nothing was played.
    @Test func stationsAreNotOnHome() {
        let station = RecentItem(
            kind: .station,
            itemID: "genre:rock",
            title: "Rock Radio",
            subtitle: "More",
            playedAt: Date(timeIntervalSince1970: 400)
        )
        let album = RecentItem(
            kind: .album,
            itemID: "al_1",
            title: "Album",
            subtitle: "Band",
            playedAt: Date(timeIntervalSince1970: 100)
        )
        let mixed = rows(CarContentBuilder.home([station, album], limits: limits))
        #expect(mixed.map(\.id) == ["recent:album:al_1"])
        #expect(CarContentBuilder.home([station], limits: limits).state == .empty(.nothingPlayedYet))
    }

    /// Hidden station entries waiting at the end of the queue are not in Up Next.
    @Test func hiddenStationSongsAreNotInUpNext() {
        let playing = song("tr_1")
        let hidden = song("tr_a1")
        let queue = PlaybackController.Queue(
            entries: [
                PlaybackController.QueueEntry(id: 1, song: playing, isStation: true, isRevealed: true),
                PlaybackController.QueueEntry(id: 2, song: hidden, isStation: true, isRevealed: false),
            ],
            currentIndex: 0
        )
        let visible = CarPlaybackState.visibleSongs(in: queue)
        #expect(visible.map(\.id) == ["tr_1"])
        let state = CarPlaybackState(queue: visible, currentIndex: 0, currentSongID: "tr_1")
        let content = CarContentBuilder.queue(playback: state, limits: limits)
        #expect(content.state == .empty(.noSongs))
    }

    /// Checks library rows, letter sections and the connection header.
    @Test func librarySectionsAndHeader() {
        let libraryRows = rows(CarContentBuilder.library(limits: limits))
        let libraryTitles: [CarText] = libraryRows.map(\.title)
        #expect(libraryTitles == [
            CarText.playlists,
            CarText.artists,
            CarText.albums,
            CarText.likedSongs,
            CarText.downloaded,
        ])
        let lastAction: CarAction? = libraryRows.last?.action
        #expect(lastAction == CarAction.open(CarRoute.downloaded))
        var allOpen = true
        for row in libraryRows where !row.opensList {
            allOpen = false
        }
        #expect(allOpen)

        let artists = [
            artist("a1", name: "Alpha", indexTitle: "A"),
            artist("b1", name: "Beta", indexTitle: "B"),
            artist("n1", name: "29", indexTitle: "#"),
        ]
        let content = CarContentBuilder.artists(artists, letters: nil, limits: limits)
        guard case .sections(let sections) = content.state else {
            Issue.record("expected sections")
            return
        }
        #expect(sections.map(\.indexTitle) == ["#", "A", "B"])
        #expect(sections.map(\.header) == [.literal("#"), .literal("A"), .literal("B")])
        #expect(sections[1].rows.map(\.title) == [.literal("Alpha")])

        // Offline puts the status in the first section's header, keeping the index title.
        let offline = CarContentBuilder.applying(.offline, to: content)
        guard case .sections(let offlineSections) = offline.state else {
            Issue.record("expected sections")
            return
        }
        #expect(offlineSections[0].header == .offline)
        #expect(offlineSections[0].indexTitle == "#")
        #expect(offlineSections[1].header == .literal("A"))
        #expect(CarContentBuilder.applying(.serverNotReachable, to: content).state
            == CarContent.sections([
                CarContent.Section(header: .serverNotReachable, indexTitle: "#", rows: sections[0].rows),
                CarContent.Section(header: .literal("A"), indexTitle: "A", rows: sections[1].rows),
                CarContent.Section(header: .literal("B"), indexTitle: "B", rows: sections[2].rows),
            ]).state)
        // Loading and empty content are unchanged.
        #expect(CarContentBuilder.applying(.offline, to: .loading).state == .loading)
        #expect(
            CarContentBuilder.applying(.offline, to: .empty(.noAlbums)).state
                == .empty(.noAlbums)
        )
        #expect(CarContentBuilder.applying(nil, to: content).state == content.state)
    }

    /// Checks rows that only change details keep their structure.
    @Test func detailOnlyChangesKeepStructure() {
        let songs = [song("tr_1", availability: .remote)]
        let before = CarContentBuilder.songs(
            .liked,
            songs: songs,
            playback: CarPlaybackState(),
            limits: limits
        )
        let after = CarContentBuilder.songs(
            .liked,
            songs: songs,
            playback: CarPlaybackState(
                pendingPick: PendingPick(
                    songID: "tr_1",
                    state: .waiting(Acquisition(id: "ac_1", targetID: "tr_1", state: .searching))
                )
            ),
            limits: limits
        )
        #expect(before.hasSameRowStructure(as: after))
        #expect(before != after)

        let rebuilt = CarContentBuilder.songs(
            .liked,
            songs: [song("tr_2")],
            playback: CarPlaybackState(),
            limits: limits
        )
        #expect(!before.hasSameRowStructure(as: rebuilt))
    }
    /// The library menu has a Downloaded row, and the downloaded screen lists its sources.
    @Test func downloadedRowsAndScreen() {
        let library = CarContentBuilder.library(limits: limits)
        #expect(rows(library).contains { $0.title == .downloaded && $0.action == .open(.downloaded) })

        let empty = CarContentBuilder.downloaded(
            sources: [],
            playlists: nil,
            albumTitles: [:],
            limits: limits
        )
        #expect(empty.state == .empty(.noDownloads))

        let content = CarContentBuilder.downloaded(
            sources: [.liked, .playlist("pl_1"), .album("al_1"), .songs],
            playlists: [playlist("pl_1", name: "Road Trip")],
            albumTitles: ["al_1": "First Album"],
            limits: limits
        )
        let downloaded = rows(content)
        #expect(downloaded.map(\.title) == [
            .songs,
            .likedSongs,
            .literal("Road Trip"),
            .literal("First Album"),
        ])
        #expect(downloaded[0].action == .open(.songs(.downloaded, title: "")))
        #expect(downloaded[1].action == .open(.songs(.liked, title: "")))
        #expect(downloaded[2].action == .open(.songs(.playlist("pl_1"), title: "Road Trip")))
        #expect(downloaded[3].action == .open(.songs(.album("al_1"), title: "First Album")))
    }

    /// A downloaded song row has no cloud mark and plays offline.
    @Test func downloadedSongRowIsNotCloud() {
        let remote = song("tr_1", availability: .remote)
        let content = CarContentBuilder.songs(
            .downloaded,
            songs: [remote],
            playback: CarPlaybackState(),
            limits: limits,
            canPlay: { _ in true },
            isOnPhone: { _ in true }
        )
        let row = rows(content)[1]
        #expect(!row.isCloud)
        #expect(row.isEnabled)
    }

}

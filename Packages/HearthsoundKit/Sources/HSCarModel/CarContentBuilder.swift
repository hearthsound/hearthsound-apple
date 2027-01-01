// SPDX-License-Identifier: MPL-2.0
// CarContentBuilder: pure mapping of stored library data and playback state to CarPlay rows.
import Foundation
import HSModel
import HSPlayback
import HSScreens

/// Pure functions turning stored library data, playback state and car limits
/// into CarPlay list content.
package enum CarContentBuilder {
    // MARK: - Screens

    /// The static Library menu.
    ///
    /// - Parameter limits: The car's list limits.
    /// - Returns: The library rows.
    package static func library(limits: CarLimits) -> CarContent {
        let rows: [CarContent.Row] = [
            CarContent.Row(
                id: "library:playlists",
                title: .playlists,
                artwork: .symbol("music.note.list"),
                opensList: true,
                action: .open(.playlists)
            ),
            CarContent.Row(
                id: "library:artists",
                title: .artists,
                artwork: .symbol("music.mic"),
                opensList: true,
                action: .open(.artists(letters: nil))
            ),
            CarContent.Row(
                id: "library:albums",
                title: .albums,
                artwork: .symbol("square.stack"),
                opensList: true,
                action: .open(.albums(letters: nil))
            ),
            CarContent.Row(
                id: "library:liked",
                title: .likedSongs,
                artwork: .symbol("heart.fill"),
                opensList: true,
                action: .open(.songs(.liked, title: ""))
            ),
            CarContent.Row(
                id: "library:downloaded",
                title: .downloaded,
                artwork: .symbol("arrow.down.circle.fill"),
                opensList: true,
                action: .open(.downloaded)
            ),
        ]
        return .sections([CarContent.Section(rows: Array(rows.prefix(limits.maximumItemCount)))])
    }

    /// The recently played list, newest first.
    ///
    /// - Parameters:
    ///   - items: The stored recent items, or nil when never read.
    ///   - limits: The car's list limits.
    /// - Returns: The home content.
    package static func home(_ items: [RecentItem]?, limits: CarLimits) -> CarContent {
        guard let items else { return .loading }
        let sorted = items.filter { $0.kind != .station }.sorted { $0.playedAt > $1.playedAt }
        if sorted.isEmpty { return .empty(.nothingPlayedYet) }
        var rows: [CarContent.Row] = []
        for item in sorted where rows.count < limits.maximumItemCount {
            if let row = recentRow(item) {
                rows.append(row)
            }
        }
        return .sections([CarContent.Section(rows: rows)])
    }

    /// The playlist list.
    ///
    /// - Parameters:
    ///   - playlists: The stored playlists, or nil when never read.
    ///   - limits: The car's list limits.
    /// - Returns: The playlist rows.
    package static func playlists(_ playlists: [Playlist]?, limits: CarLimits) -> CarContent {
        guard let playlists else { return .loading }
        if playlists.isEmpty { return .empty(.noPlaylists) }
        var rows: [CarContent.Row] = []
        for playlist in playlists where rows.count < limits.maximumItemCount {
            rows.append(CarContent.Row(
                id: "playlist:\(playlist.id)",
                title: .literal(playlist.name),
                detail: .songCount(playlist.songCount),
                artwork: .remote(id: playlist.id, placeholder: "music.note.list"),
                opensList: true,
                action: .open(.songs(.playlist(playlist.id), title: playlist.name))
            ))
        }
        return .sections([CarContent.Section(rows: rows)])
    }

    /// The artist list, sectioned by index letter or grouped into letter ranges.
    ///
    /// - Parameters:
    ///   - artists: The stored artists, or nil when never read.
    ///   - letters: The letter range shown, or nil for the whole list.
    ///   - limits: The car's list limits.
    /// - Returns: The artist content.
    package static func artists(
        _ artists: [Artist]?,
        letters: ClosedRange<Int>?,
        limits: CarLimits
    ) -> CarContent {
        let items = artists?.map { artist -> LetterItem in
            let letter = normalizedLetter(artist.indexTitle)
            return LetterItem(
                letter: letter,
                value: letterValue(letter),
                row: CarContent.Row(
                    id: "artist:\(artist.id)",
                    title: .literal(artist.name),
                    artwork: .remote(id: artist.id, placeholder: "music.mic"),
                    opensList: true,
                    action: .open(.artist(artist))
                )
            )
        }
        return lettered(
            items,
            letters: letters,
            limits: limits,
            emptyText: .noArtists,
            symbol: "music.mic",
            groupPrefix: "letters:artists",
            makeRoute: { .artists(letters: $0) }
        )
    }

    /// The album list, sectioned by sort letter or grouped into letter ranges.
    ///
    /// - Parameters:
    ///   - albums: The stored albums, or nil when never read.
    ///   - letters: The letter range shown, or nil for the whole list.
    ///   - limits: The car's list limits.
    /// - Returns: The album content.
    package static func albums(
        _ albums: [Album]?,
        letters: ClosedRange<Int>?,
        limits: CarLimits
    ) -> CarContent {
        let items = albums?.map { album -> LetterItem in
            let letter = albumLetter(album)
            return LetterItem(letter: letter, value: letterValue(letter), row: albumRow(album))
        }
        return lettered(
            items,
            letters: letters,
            limits: limits,
            emptyText: .noAlbums,
            symbol: "square.stack",
            groupPrefix: "letters:albums",
            makeRoute: { .albums(letters: $0) }
        )
    }

    /// One artist's screen: all songs first, then the artist's albums.
    ///
    /// - Parameters:
    ///   - artist: The artist.
    ///   - albums: The artist's stored albums, or nil when never read.
    ///   - limits: The car's list limits.
    /// - Returns: The artist screen content.
    package static func artist(
        _ artist: Artist,
        albums: [Album]?,
        limits: CarLimits
    ) -> CarContent {
        var rows: [CarContent.Row] = [
            CarContent.Row(
                id: "artist:\(artist.id):all-songs",
                title: .allSongs,
                artwork: .remote(id: artist.id, placeholder: "music.note.list"),
                opensList: true,
                action: .open(.songs(.artist(artist.id), title: artist.name))
            ),
        ]
        for album in albums ?? [] where rows.count < limits.maximumItemCount {
            rows.append(albumRow(album))
        }
        return .sections([CarContent.Section(rows: rows)])
    }

    /// One collection's songs, with a shuffle row first unless it is an
    /// artist's songs.
    ///
    /// - Parameters:
    ///   - collection: The collection.
    ///   - songs: The stored songs, or nil when never read.
    ///   - playback: The playback state.
    ///   - limits: The car's list limits.
    /// - Returns: The song list content.
    package static func songs(
        _ collection: SongCollection,
        songs: [Song]?,
        playback: CarPlaybackState,
        limits: CarLimits,
        canPlay: (Song) -> Bool = { $0.availability.isStored },
        isOnPhone: (String) -> Bool = { _ in false }
    ) -> CarContent {
        guard let songs else { return .loading }
        if songs.isEmpty { return .empty(.noSongs) }
        var rows: [CarContent.Row] = []
        if case .artist = collection {
            // An artist's songs have no shuffle row.
        } else {
            rows.append(CarContent.Row(
                id: "shuffle",
                title: .shuffle,
                artwork: .symbol("shuffle"),
                action: .shuffle
            ))
        }
        for (index, song) in songs.enumerated() where rows.count < limits.maximumItemCount {
            rows.append(songRow(
                song,
                listIndex: index,
                playback: playback,
                canPlay: canPlay,
                isOnPhone: isOnPhone
            ))
        }
        return .sections([CarContent.Section(rows: rows)])
    }

    /// The downloaded screen: Songs, Liked Songs when it is a source, then playlists and albums.
    ///
    /// - Parameters:
    ///   - sources: The download sources.
    ///   - playlists: The stored playlist list, or nil when never read.
    ///   - albumTitles: The stored titles of downloaded albums, by album id.
    ///   - limits: The car's list limits.
    /// - Returns: The downloaded content.
    package static func downloaded(
        sources: [DownloadSource],
        playlists: [Playlist]?,
        albumTitles: [String: String],
        limits: CarLimits
    ) -> CarContent {
        if sources.isEmpty { return .empty(.noDownloads) }
        var rows: [CarContent.Row] = [
            CarContent.Row(
                id: "downloaded:songs",
                title: .songs,
                artwork: .symbol("music.note"),
                opensList: true,
                action: .open(.songs(.downloaded, title: ""))
            ),
        ]
        if sources.contains(.liked) {
            rows.append(CarContent.Row(
                id: "downloaded:liked",
                title: .likedSongs,
                artwork: .symbol("heart.fill"),
                opensList: true,
                action: .open(.songs(.liked, title: ""))
            ))
        }
        let storedPlaylists = playlists ?? []
        for source in sources {
            if case .playlist(let id) = source {
                let name = storedPlaylists.first { $0.id == id }?.name ?? "Playlist"
                rows.append(CarContent.Row(
                    id: "downloaded:playlist:\(id)",
                    title: .literal(name),
                    artwork: .remote(id: id, placeholder: "music.note.list"),
                    opensList: true,
                    action: .open(.songs(.playlist(id), title: name))
                ))
            }
        }
        for source in sources {
            if case .album(let id) = source {
                let name = albumTitles[id] ?? "Album"
                rows.append(CarContent.Row(
                    id: "downloaded:album:\(id)",
                    title: .literal(name),
                    artwork: .remote(id: id, placeholder: "square.stack"),
                    opensList: true,
                    action: .open(.songs(.album(id), title: name))
                ))
            }
        }
        return .sections([CarContent.Section(rows: Array(rows.prefix(limits.maximumItemCount)))])
    }

    /// The songs after the playing one.
    ///
    /// The list shows the first songs that fit the car's limits; the playback
    /// queue keeps all of them.
    ///
    /// - Parameters:
    ///   - playback: The playback state.
    ///   - limits: The car's list limits.
    /// - Returns: The Up Next content.
    package static func queue(
        playback: CarPlaybackState,
        limits: CarLimits,
        canPlay: (Song) -> Bool = { $0.availability.isStored },
        isOnPhone: (String) -> Bool = { _ in false }
    ) -> CarContent {
        guard let current = playback.currentIndex,
              playback.queue.indices.contains(current)
        else { return .empty(.noSongs) }
        var rows: [CarContent.Row] = []
        for index in playback.queue.indices.dropFirst(current + 1).prefix(limits.maximumItemCount) {
            let song = playback.queue[index]
            let stored = song.availability.isStored
            let pending = playback.pendingPick?.songID == song.id
                ? pendingMessage(playback.pendingPick)
                : nil
            let detail = songDetail(song, pending: pending)
            rows.append(CarContent.Row(
                id: "queue:\(index):\(song.id)",
                title: .literal(song.title),
                detail: detail,
                artwork: songArtwork(song),
                isCloud: !stored && !isOnPhone(song.id),
                isEnabled: canPlay(song),
                opensList: false,
                action: .queueIndex(index)
            ))
        }
        if rows.isEmpty { return .empty(.noSongs) }
        return .sections([CarContent.Section(rows: rows)])
    }

    /// Puts a connection problem in the first section's header.
    ///
    /// - Parameters:
    ///   - header: The connection problem, or nil when online.
    ///   - content: The content to decorate.
    /// - Returns: The content with the status header.
    package static func applying(
        _ header: CarConnectionHeader?,
        to content: CarContent
    ) -> CarContent {
        guard let header, case .sections(var sections) = content.state, !sections.isEmpty else {
            return content
        }
        let first = sections[0]
        let text: CarText = header == .offline ? .offline : .serverNotReachable
        sections[0] = CarContent.Section(
            header: text,
            indexTitle: first.indexTitle,
            rows: first.rows
        )
        return .sections(sections)
    }

    // MARK: - Letters

    /// The sort value of an index letter, with `#` before the letters.
    ///
    /// - Parameter letter: The letter, such as `A` or `#`.
    /// - Returns: The value used for range filters and ordering.
    package static func letterValue(_ letter: String) -> Int {
        guard let first = letter.uppercased().first else { return 0 }
        if first == "#" { return 0 }
        return Int(first.unicodeScalars.first?.value ?? 0)
    }

    /// The index letter of an album: the first letter of its sort name, else `#`.
    ///
    /// - Parameter album: The album.
    /// - Returns: One uppercase letter or `#`.
    package static func albumLetter(_ album: Album) -> String {
        normalizedLetter(album.sortName)
    }

    // MARK: - Helpers

    /// A lettered item ready for grouping.
    private struct LetterItem {
        let letter: String
        let value: Int
        let row: CarContent.Row
    }

    /// One group of items under a letter.
    private struct LetterGroup {
        let letter: String
        let value: Int
        let rows: [CarContent.Row]
    }

    /// Normalizes a raw index title or sort name to one uppercase letter or `#`.
    private static func normalizedLetter(_ raw: String?) -> String {
        guard let raw, let first = raw.first else { return "#" }
        let upper = String(first).uppercased()
        guard let scalar = upper.unicodeScalars.first, (65...90).contains(scalar.value) else {
            return "#"
        }
        return upper
    }

    /// Lays out lettered items: letter sections when they fit, letter ranges
    /// when the whole list is too long, or the first rows that fit.
    private static func lettered(
        _ items: [LetterItem]?,
        letters: ClosedRange<Int>?,
        limits: CarLimits,
        emptyText: CarText,
        symbol: String,
        groupPrefix: String,
        makeRoute: (ClosedRange<Int>) -> CarRoute
    ) -> CarContent {
        guard var list = items else { return .loading }
        if let letters {
            list = list.filter { letters.contains($0.value) }
        }
        if list.isEmpty { return .empty(emptyText) }

        var grouped: [Int: (letter: String, rows: [CarContent.Row])] = [:]
        for item in list {
            grouped[item.value, default: (letter: item.letter, rows: [])].rows.append(item.row)
        }
        let groups: [LetterGroup] = grouped
            .map { LetterGroup(letter: $0.value.letter, value: $0.key, rows: $0.value.rows) }
            .sorted { $0.value < $1.value }

        let maxRows = max(1, limits.maximumItemCount)
        let maxSections = max(1, limits.maximumSectionCount)
        let fits = list.count <= maxRows && groups.count <= maxSections
        if fits {
            let sections = groups.map { group in
                CarContent.Section(
                    header: .literal(group.letter),
                    indexTitle: group.letter,
                    rows: group.rows
                )
            }
            return .sections(sections)
        }

        // The whole list is too long: show even ranges of letters as rows.
        if letters == nil, groups.count > 1 {
            let groupCount = min(maxRows, groups.count)
            let base = groups.count / groupCount
            let extra = groups.count % groupCount
            var rows: [CarContent.Row] = []
            var index = 0
            for number in 0..<groupCount {
                let size = base + (number < extra ? 1 : 0)
                let slice = groups[index..<(index + size)]
                guard let first = slice.first, let last = slice.last else { break }
                let range = first.value...last.value
                rows.append(CarContent.Row(
                    id: "\(groupPrefix):\(first.letter)-\(last.letter)",
                    title: .letterRange(first: first.letter, last: last.letter),
                    artwork: .symbol(symbol),
                    opensList: true,
                    action: .open(makeRoute(range))
                ))
                index += size
            }
            return .sections([CarContent.Section(rows: rows)])
        }

        // A letter range (or a single letter) that is still too long: first rows that fit.
        var sections: [CarContent.Section] = []
        var remaining = maxRows
        for group in groups {
            if sections.count >= maxSections || remaining <= 0 { break }
            let take = min(group.rows.count, remaining)
            sections.append(CarContent.Section(
                header: .literal(group.letter),
                indexTitle: group.letter,
                rows: Array(group.rows.prefix(take))
            ))
            remaining -= take
        }
        return .sections(sections)
    }

    /// One recently played row.
    private static func recentRow(_ item: RecentItem) -> CarContent.Row? {
        let symbol: String
        let action: CarAction
        switch item.kind {
        case .playlist:
            symbol = "music.note.list"
            action = .open(.songs(.playlist(item.itemID), title: item.title))
        case .album:
            symbol = "square.stack"
            action = .open(.songs(.album(item.itemID), title: item.title))
        case .artist:
            symbol = "music.mic"
            let artist = Artist(id: item.itemID, name: item.title, indexTitle: "#")
            action = .open(.artist(artist))
        case .station:
            return nil
        }
        return CarContent.Row(
            id: "recent:\(item.kind.rawValue):\(item.itemID)",
            title: .literal(item.title),
            detail: item.subtitle.isEmpty ? nil : .literal(item.subtitle),
            artwork: .remote(id: item.itemID, placeholder: symbol),
            opensList: true,
            action: action
        )
    }

    /// One album row.
    private static func albumRow(_ album: Album) -> CarContent.Row {
        CarContent.Row(
            id: "album:\(album.id)",
            title: .literal(album.title),
            detail: album.artistLine.isEmpty ? nil : .literal(album.artistLine),
            artwork: .remote(id: album.id, placeholder: "square.stack"),
            opensList: true,
            action: .open(.songs(.album(album.id), title: album.title))
        )
    }

    /// One song row in a collection's list.
    private static func songRow(
        _ song: Song,
        listIndex: Int,
        playback: CarPlaybackState,
        canPlay: (Song) -> Bool,
        isOnPhone: (String) -> Bool
    ) -> CarContent.Row {
        let stored = song.availability.isStored
        let pending = playback.pendingPick?.songID == song.id
            ? pendingMessage(playback.pendingPick)
            : nil
        return CarContent.Row(
            id: "song:\(listIndex):\(song.id)",
            title: .literal(song.title),
            detail: songDetail(song, pending: pending),
            artwork: songArtwork(song),
            isPlaying: playback.currentSongID == song.id,
            isCloud: !stored && !isOnPhone(song.id),
            isEnabled: canPlay(song),
            opensList: false,
            action: .play(startIndex: listIndex)
        )
    }

    /// The detail line of a song row: the pending pick's status when it is
    /// pending, otherwise the artist line.
    private static func songDetail(_ song: Song, pending: StatusMessage?) -> CarText? {
        if let pending {
            return .status(pending)
        }
        return song.artistLine.isEmpty ? nil : .literal(song.artistLine)
    }

    /// The artwork of a song row.
    private static func songArtwork(_ song: Song) -> CarArtwork {
        guard song.hasImage else { return .symbol("music.note") }
        return .remote(id: song.albumID ?? song.id, placeholder: "music.note")
    }

    /// The status message of a pending pick.
    private static func pendingMessage(_ pick: PendingPick?) -> StatusMessage? {
        guard let pick else { return nil }
        switch pick.state {
        case .waiting(let acquisition):
            return StatusMessage(acquisition: acquisition)
        case .failed(let failure):
            return StatusMessage(failure: failure)
        }
    }
}

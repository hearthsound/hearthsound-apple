// SPDX-License-Identifier: MPL-2.0
// CarModel: CarPlay routes, row content, actions and playback state descriptions.
import Foundation
import HSModel
import HSPlayback
import HSScreens

/// One CarPlay screen.
package enum CarRoute: Hashable, Sendable {
    /// Recently played.
    case home
    /// The static library menu.
    case library
    /// The playlist list.
    case playlists
    /// The artist list, optionally narrowed to a range of letters.
    case artists(letters: ClosedRange<Int>?)
    /// The album list, optionally narrowed to a range of letters.
    case albums(letters: ClosedRange<Int>?)
    /// One artist and their albums.
    case artist(Artist)
    /// One collection's songs with a screen title.
    case songs(SongCollection, title: String)
    /// The songs after the playing one.
    case queue
}

/// A piece of text shown in CarPlay.
///
/// Fixed words are cases, so the model stays free of localization and the UI
/// layer owns every visible string. Data such as names and titles is `.literal`.
package enum CarText: Equatable, Sendable {
    /// Data from the library, such as a song, playlist or artist name.
    case literal(String)
    /// The Home tab.
    case home
    /// The Library tab.
    case library
    /// The playlist list title.
    case playlists
    /// The artist list title.
    case artists
    /// The album list title.
    case albums
    /// The caller's liked songs.
    case likedSongs
    /// All of one artist's songs.
    case allSongs
    /// The shuffle row.
    case shuffle
    /// The Up Next list.
    case upNext
    /// The empty recently played list.
    case nothingPlayedYet
    /// The empty playlist list.
    case noPlaylists
    /// The empty artist list.
    case noArtists
    /// The empty album list.
    case noAlbums
    /// The empty song list.
    case noSongs
    /// The signed-out or rejected-key state.
    case notSignedIn
    /// The unreadable saved-account state.
    case couldNotReadSavedAccount
    /// The server-too-new state.
    case updateRequired
    /// The offline connection header.
    case offline
    /// The unreachable server connection header.
    case serverNotReachable
    /// A playlist's song count.
    case songCount(Int)
    /// A range of index letters, such as A to C.
    case letterRange(first: String, last: String)
    /// An acquisition or playback status message.
    case status(StatusMessage)
}

/// The leading image of a CarPlay row.
package enum CarArtwork: Equatable, Sendable {
    /// No image.
    case none
    /// An SF Symbol.
    case symbol(String)
    /// An image fetched by id, with an SF Symbol shown until it loads.
    case remote(id: String, placeholder: String)
}

/// What a CarPlay row does when picked.
package enum CarAction: Equatable, Sendable {
    /// Opens another screen.
    case open(CarRoute)
    /// Plays the screen's song list starting at this index.
    case play(startIndex: Int)
    /// Shuffles the screen's song list.
    case shuffle
    /// Jumps to this index of the playing queue.
    case queueIndex(Int)
}

/// A connection problem shown as the first section's header.
package enum CarConnectionHeader: Equatable, Sendable {
    /// The device has no network connection.
    case offline
    /// The server did not answer.
    case serverNotReachable
}

/// The content of one CarPlay list screen.
package struct CarContent: Equatable, Sendable {
    /// What the screen shows.
    package enum State: Equatable, Sendable {
        /// The list has not been read yet.
        case loading
        /// The list is empty, with the text to show.
        case empty(CarText)
        /// The list's sections.
        case sections([Section])
    }

    /// One section of a list.
    package struct Section: Equatable, Sendable {
        /// The section header, when it has one.
        package let header: CarText?
        /// The letter shown in the index bar, when the section has one.
        package let indexTitle: String?
        /// The rows in order.
        package let rows: [Row]

        /// Creates a section.
        ///
        /// - Parameters:
        ///   - header: The section header, when it has one.
        ///   - indexTitle: The index-bar letter, when it has one.
        ///   - rows: The rows in order.
        package init(header: CarText? = nil, indexTitle: String? = nil, rows: [Row]) {
            self.header = header
            self.indexTitle = indexTitle
            self.rows = rows
        }
    }

    /// One row of a list.
    package struct Row: Equatable, Sendable, Identifiable {
        /// A stable id across updates.
        package let id: String
        /// The primary text.
        package let title: CarText
        /// The secondary text, when there is one.
        package let detail: CarText?
        /// The leading image.
        package let artwork: CarArtwork
        /// Whether the row is the current song.
        package let isPlaying: Bool
        /// Whether the row's song is not stored yet.
        package let isCloud: Bool
        /// Whether the row can be picked.
        package let isEnabled: Bool
        /// Whether picking the row opens another list.
        package let opensList: Bool
        /// What picking the row does.
        package let action: CarAction

        /// Creates a row.
        ///
        /// - Parameters:
        ///   - id: A stable id across updates.
        ///   - title: The primary text.
        ///   - detail: The secondary text, when there is one.
        ///   - artwork: The leading image.
        ///   - isPlaying: Whether the row is the current song.
        ///   - isCloud: Whether the row's song is not stored yet.
        ///   - isEnabled: Whether the row can be picked.
        ///   - opensList: Whether picking opens another list.
        ///   - action: What picking the row does.
        package init(
            id: String,
            title: CarText,
            detail: CarText? = nil,
            artwork: CarArtwork = .none,
            isPlaying: Bool = false,
            isCloud: Bool = false,
            isEnabled: Bool = true,
            opensList: Bool = false,
            action: CarAction
        ) {
            self.id = id
            self.title = title
            self.detail = detail
            self.artwork = artwork
            self.isPlaying = isPlaying
            self.isCloud = isCloud
            self.isEnabled = isEnabled
            self.opensList = opensList
            self.action = action
        }
    }

    /// What the screen shows.
    package let state: State

    /// Creates content in a state.
    ///
    /// - Parameter state: What the screen shows.
    package init(state: State) {
        self.state = state
    }

    /// The loading content.
    package static let loading = CarContent(state: .loading)

    /// Empty content with a message.
    ///
    /// - Parameter text: The message to show.
    /// - Returns: Empty content.
    package static func empty(_ text: CarText) -> CarContent {
        CarContent(state: .empty(text))
    }

    /// Content with sections.
    ///
    /// - Parameter sections: The sections in order.
    /// - Returns: Section content.
    package static func sections(_ sections: [Section]) -> CarContent {
        CarContent(state: .sections(sections))
    }

    /// Whether two contents have the same rows in the same order and only
    /// differ in row details.
    ///
    /// - Parameter other: The other content.
    /// - Returns: True when the list may update its rows in place.
    package func hasSameRowStructure(as other: CarContent) -> Bool {
        guard case .sections(let lhs) = state, case .sections(let rhs) = other.state else {
            return false
        }
        guard lhs.count == rhs.count else { return false }
        for (left, right) in zip(lhs, rhs) {
            guard left.header == right.header,
                  left.indexTitle == right.indexTitle,
                  left.rows.count == right.rows.count
            else { return false }
            for (leftRow, rightRow) in zip(left.rows, right.rows) {
                guard leftRow.id == rightRow.id,
                      leftRow.title == rightRow.title,
                      leftRow.artwork == rightRow.artwork,
                      leftRow.opensList == rightRow.opensList,
                      leftRow.action == rightRow.action
                else { return false }
            }
        }
        return true
    }
}

/// The limits of the car's list screens.
package struct CarLimits: Equatable, Sendable {
    /// How many rows a list screen shows.
    package var maximumItemCount: Int
    /// How many sections a list screen shows.
    package var maximumSectionCount: Int

    /// Creates limits.
    ///
    /// - Parameters:
    ///   - maximumItemCount: The row limit.
    ///   - maximumSectionCount: The section limit.
    package init(maximumItemCount: Int = 12, maximumSectionCount: Int = 12) {
        self.maximumItemCount = max(1, maximumItemCount)
        self.maximumSectionCount = max(1, maximumSectionCount)
    }
}

/// The playback state the content builder reads.
package struct CarPlaybackState: Equatable, Sendable {
    /// The queue in play order.
    package let queue: [Song]
    /// The playing song's index.
    package let currentIndex: Int?
    /// The playing song's id, when there is one.
    package let currentSongID: String?
    /// Whether the account may acquire remote songs.
    package let canAcquire: Bool
    /// The song picked while another plays, when one is pending.
    package let pendingPick: PendingPick?

    /// Creates a playback state.
    ///
    /// - Parameters:
    ///   - queue: The queue in play order.
    ///   - currentIndex: The playing song's index.
    ///   - currentSongID: The playing song's id.
    ///   - canAcquire: Whether the account may acquire remote songs.
    ///   - pendingPick: The pending pick.
    package init(
        queue: [Song] = [],
        currentIndex: Int? = nil,
        currentSongID: String? = nil,
        canAcquire: Bool = false,
        pendingPick: PendingPick? = nil
    ) {
        self.queue = queue
        self.currentIndex = currentIndex
        self.currentSongID = currentSongID
        self.canAcquire = canAcquire
        self.pendingPick = pendingPick
    }

    /// Reads the current playback state.
    ///
    /// - Parameter playback: The playback controller.
    @MainActor
    package init(playback: PlaybackController) {
        let items = Self.visibleSongs(in: playback.queue)
        let index = playback.queue.currentIndex
        let valid = index.flatMap { items.indices.contains($0) ? $0 : nil }
        self.queue = items
        self.currentIndex = valid
        self.currentSongID = valid.map { items[$0].id }
        self.canAcquire = playback.canAcquire && AcquisitionService.isAvailable
        self.pendingPick = playback.pendingPick
    }

    /// The songs the car may show: the visible prefix, without hidden station
    /// entries waiting at the end of the queue.
    ///
    /// - Parameter queue: The player's queue.
    /// - Returns: The visible songs in play order.
    package static func visibleSongs(in queue: PlaybackController.Queue) -> [Song] {
        Array(queue.entries.prefix(queue.visibleCount)).map(\.song)
    }
}

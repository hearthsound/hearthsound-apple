// SPDX-License-Identifier: MPL-2.0
// HomeModel: the customizable Home layout, its shelf contents and refreshes.
import Foundation
import HSModel
import HSStore
import HSTransport
import Observation

/// Home's shelves: the stored layout of shown and ordered sections, the latest
/// content of each section, and the refreshes that fill them.
///
/// Each shown section follows its own store stream, so cached content shows at
/// once. A refresh re-reads the shown sections four at a time. Hidden sections
/// are not refreshed; switching one on refreshes it. Random sections are drawn
/// at session start, when switched on and by pull to refresh, not after each
/// library change.
@MainActor
@Observable
package final class HomeModel {
    /// What one Home section shows.
    package enum Content: Equatable, Sendable {
        /// A shelf of cards and the seed artist of Because You Listen, when known.
        case items([ShelfItem], seedName: String?)
        /// A short list of songs.
        case songs([Song])

        /// Whether the section has nothing to show.
        package var isEmpty: Bool {
            switch self {
            case .items(let items, _):
                return items.isEmpty
            case .songs(let songs):
                return songs.isEmpty
            }
        }
    }

    /// The section order and hidden set.
    package private(set) var layout: HomeLayout
    /// The latest content of each section that has some.
    package private(set) var contents: [HomeSection: Content] = [:]
    /// The sections whose last refresh failed.
    package private(set) var failed: Set<HomeSection> = []
    /// Whether the first full refresh has finished.
    package private(set) var hasCompletedRefresh = false
    /// Called when a refresh is rejected as unauthorized.
    package var onUnauthorized: (() -> Void)?

    private static let layoutKey = "home"
    private let store: LibraryStore
    private let sync: LibrarySync
    private let clock: any HSTiming
    private var followers: [HomeSection: Task<Void, Never>] = [:]
    private var refreshTask: Task<Void, Never>?
    private var discoveryTask: Task<Void, Never>?
    private var refreshQueued = false
    private var refreshQueuedRandom = false

    /// Creates the Home model and starts following the shown sections.
    ///
    /// - Parameters:
    ///   - store: The local library store.
    ///   - sync: The library refresher.
    ///   - clock: The clock for the discovery debounce.
    package init(
        store: LibraryStore,
        sync: LibrarySync,
        clock: any HSTiming = SystemTiming()
    ) {
        self.store = store
        self.sync = sync
        self.clock = clock
        self.layout = store.setting(HomeLayout.self, key: Self.layoutKey) ?? .standard
        followShownSections()
    }

    /// Shows or hides one section and refreshes it when it is switched on.
    ///
    /// - Parameters:
    ///   - section: The section to change.
    ///   - shown: Whether the section is shown.
    package func setShown(_ section: HomeSection, _ shown: Bool) {
        var updated = layout
        updated.setShown(section, shown)
        guard updated != layout else { return }
        layout = updated
        saveLayout()
        if shown {
            follow(section)
            Task { [weak self] in
                await self?.refreshSections([section])
            }
        } else {
            followers[section]?.cancel()
            followers[section] = nil
            contents.removeValue(forKey: section)
        }
    }

    /// Moves sections to a new position.
    ///
    /// - Parameters:
    ///   - source: The offsets being moved.
    ///   - destination: The insertion offset before the move.
    package func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var updated = layout
        updated.move(fromOffsets: source, toOffset: destination)
        guard updated != layout else { return }
        layout = updated
        saveLayout()
    }

    /// Stops every follower and refresh, as on sign-out.
    package func stop() {
        for task in followers.values {
            task.cancel()
        }
        followers = [:]
        refreshTask?.cancel()
        refreshTask = nil
        discoveryTask?.cancel()
        discoveryTask = nil
        refreshQueued = false
    }

    /// Refreshes the shown sections, four at a time.
    ///
    /// One run happens at a time; a call arriving during a run repeats once
    /// after it.
    ///
    /// - Parameter includingRandom: Whether the random sections are drawn
    ///   again. Session start and pull to refresh pass true; library changes
    ///   and reconnections pass false.
    package func refresh(includingRandom: Bool) async {
        refreshQueued = true
        refreshQueuedRandom = refreshQueuedRandom || includingRandom
        if let running = refreshTask {
            await running.value
            return
        }
        while refreshQueued {
            refreshQueued = false
            let random = refreshQueuedRandom
            refreshQueuedRandom = false
            let task = Task<Void, Never> { @MainActor [weak self] in
                guard let self else { return }
                await self.runRefresh(includingRandom: random)
            }
            refreshTask = task
            await task.value
            refreshTask = nil
        }
    }

    /// Schedules the discovery sections to refresh five seconds after the
    /// last indexer update.
    package func entityUpdated() {
        discoveryTask?.cancel()
        let clock = self.clock
        discoveryTask = Task<Void, Never> { @MainActor [weak self] in
            do {
                try await clock.sleep(for: 5)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            let sections = self.layout.shownSections.filter(\.isDiscovery)
            await self.refreshSections(sections)
        }
    }

    /// The full refresh: every shown section, and the random ones when asked
    /// or when their last refresh failed.
    ///
    /// Pull to refresh, Try Again and the first load all run this, so the
    /// recent, playlist and liked-song shelves are refreshed and their errors
    /// recorded here too.
    private func runRefresh(includingRandom: Bool) async {
        let sections = layout.shownSections.filter { section in
            switch section {
            case .randomAlbums, .randomSongs:
                return includingRandom || failed.contains(section)
            default:
                return true
            }
        }
        await refreshSections(sections)
        hasCompletedRefresh = true
    }

    /// Refreshes a list of sections, four at a time.
    private func refreshSections(_ sections: [HomeSection]) async {
        guard !sections.isEmpty else { return }
        let window = 4
        let jobs: [(HomeSection, LibrarySync.Part)] = sections.map { ($0, part(for: $0)) }
        let sync = self.sync
        let results = await withTaskGroup(of: (HomeSection, HSError?).self) { group in
            var next = 0
            func addNext() {
                guard next < jobs.count else { return }
                let (section, part) = jobs[next]
                next += 1
                group.addTask {
                    let error = await sync.refresh(part)
                    return (section, error)
                }
            }
            for _ in 0..<min(window, jobs.count) {
                addNext()
            }
            var collected: [(HomeSection, HSError?)] = []
            for await result in group {
                collected.append(result)
                addNext()
            }
            return collected
        }
        for (section, error) in results {
            if error != nil {
                failed.insert(section)
            } else {
                failed.remove(section)
            }
        }
    }

    /// The sync part that fills one section.
    private func part(for section: HomeSection) -> LibrarySync.Part {
        switch section {
        case .recentlyPlayed:
            return .recent
        case .generatedPlaylists:
            return .playlists
        case .likedSongs:
            return .songs(.liked)
        case .randomSongs:
            return .songs(.random)
        default:
            return .home(section)
        }
    }

    /// Saves the layout in the `home` setting.
    private func saveLayout() {
        let value = layout
        let store = self.store
        Task {
            await store.setSetting(value, key: Self.layoutKey)
        }
    }

    /// Starts following every shown section.
    private func followShownSections() {
        for section in layout.shownSections {
            follow(section)
        }
    }

    /// Follows one section's store stream.
    private func follow(_ section: HomeSection) {
        guard followers[section] == nil else { return }
        let stream = contentStream(for: section)
        followers[section] = Task { @MainActor [weak self] in
            for await value in stream {
                guard !Task.isCancelled, let self else { return }
                if let content = value {
                    self.contents[section] = content
                } else {
                    self.contents.removeValue(forKey: section)
                }
            }
        }
    }

    /// The content stream of one section, mapped from its store streams.
    private func contentStream(for section: HomeSection) -> AsyncStream<Content?> {
        switch section {
        case .recentlyPlayed:
            return LibraryStreams.map(store.recentItems()) { recent in
                recent.map { items in
                    .items(items.compactMap(Self.shelfItem(for:)), seedName: nil)
                }
            }
        case .generatedPlaylists:
            return LibraryStreams.map(store.playlists()) { playlists in
                playlists.map { items in
                    .items(
                        items.filter { $0.generatedBy != nil }.map { .playlist($0) },
                        seedName: nil
                    )
                }
            }
        case .likedSongs:
            return LibraryStreams.map(store.songStream(in: .liked)) { songs in
                songs.map { .songs($0) }
            }
        case .randomSongs:
            return LibraryStreams.map(store.songStream(in: .random)) { songs in
                songs.map { .songs($0) }
            }
        default:
            return LibraryStreams.map(store.page(HomeShelf.self, key: .home(section))) { shelf in
                shelf.map { Content.items($0.items, seedName: $0.seedName) }
            }
        }
    }

    /// Maps one recently played item to the card it shows on Home.
    private static func shelfItem(for item: RecentItem) -> ShelfItem? {
        switch item.kind {
        case .album:
            return .album(Album(
                id: item.itemID,
                title: item.title,
                artistLine: item.subtitle,
                edition: item.edition,
                year: item.year,
                inLibrary: false
            ))
        case .artist:
            return .artist(Artist(id: item.itemID, name: item.title, inLibrary: false))
        case .playlist:
            return .playlist(Playlist(
                id: item.itemID,
                name: item.title,
                songCount: item.songCount ?? 0,
                covers: item.covers
            ))
        case .station:
            return item.station.map { .station($0) }
        }
    }
}

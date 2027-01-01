// SPDX-License-Identifier: MPL-2.0
// RadioScreen: the Radio tab with recommended stations, recently played stations and genre stations.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// What the Radio tab shows: each part is nil until its stored stream delivers.
struct RadioPage: Equatable, Sendable {
    /// The Recommended Stations shelf.
    var stations: HomeShelf?
    /// The recently played items; only the station cards are shown.
    var recent: [RecentItem]?
    /// The stored genres.
    var genres: [Genre]?
}

/// The Radio tab: recommended stations, recently played stations and one row
/// per genre that starts a station.
struct RadioScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var part: LibraryPart<RadioPage>

    @Environment(Router.self) private var router

    /// Creates the tab and its part, combining the three stored streams.
    init(session: SessionModel) {
        self.session = session
        _part = State(initialValue: LibraryPart<RadioPage>(
            stream: { [library = session.library] in
                let stations = library.page(HomeShelf.self, key: .home(.recommendedStations))
                let recent = library.recentItems()
                let genres = library.page([Genre].self, key: .genres)
                let pair = LibraryStreams.combine(stations, recent) { shelf, items in
                    PairBox(shelf, items)
                }
                return LibraryStreams.combine(pair, genres) { box, list in
                    RadioPage(stations: box?.first, recent: box?.second, genres: list)
                }
            },
            refresh: { [sync = session.sync] in
                async let stations: HSError? = sync.refresh(.home(.recommendedStations))
                async let recent: HSError? = sync.refresh(.recent)
                async let genres: HSError? = sync.refresh(.genres)
                let errors = await [stations, recent, genres]
                return errors.compactMap { $0 }.first
            }
        ))
    }

    /// The tab content.
    var body: some View {
        Group {
            switch part.phase {
            case .loading:
                loadingView
            case .failed:
                PartFailureView(session: session) {
                    Task { await part.refresh() }
                }
            case .notFound:
                PartFailureView(session: session) {
                    Task { await part.refresh() }
                }
            case .content(let page):
                if showsFailure(page) {
                    PartFailureView(session: session) {
                        Task { await part.refresh() }
                    }
                } else {
                    content(page)
                }
            }
        }
        .tabRootTitle(Text("Radio", bundle: #bundle), session: session)
        .sessionChrome(session)
        .task {
            await part.follow()
        }
        .onChange(of: session.libraryRevision) { _, _ in
            Task { await part.refresh() }
        }
        .onChange(of: session.connectionStatus) { old, new in
            guard new == .online, old != .online else { return }
            if part.refreshError != nil {
                Task { await part.refresh() }
            }
        }
    }

    /// Whether the failure view takes the place of the content: a refresh
    /// failed, nothing stored is shown, and a part has not been delivered yet.
    ///
    /// An empty tab that was stored stays empty when a refresh fails.
    ///
    /// - Parameter page: The parts delivered so far.
    /// - Returns: True when the failure view is shown.
    private func showsFailure(_ page: RadioPage) -> Bool {
        guard part.refreshError != nil else { return false }
        let missing = page.stations == nil || page.recent == nil || page.genres == nil
        return missing && !hasAnything(page)
    }

    /// Whether any stored part has cards to show.
    ///
    /// - Parameter page: The parts delivered so far.
    /// - Returns: True when a station or genre is stored.
    private func hasAnything(_ page: RadioPage) -> Bool {
        let stations = page.stations?.items.contains { item in
            if case .station = item { return true }
            return false
        } ?? false
        let recent = (page.recent ?? []).contains { $0.kind == .station && $0.station != nil }
        return stations || recent || !(page.genres ?? []).isEmpty
    }

    /// Nothing stored yet and no error: the Recommended Stations title over
    /// placeholder cards.
    private var loadingView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HomeShelfPlaceholder(section: .recommendedStations)
            }
            .padding(.top, 12)
        }
        .pageBottomSpace()
        .refreshable {
            await session.reconnectIfNeeded()
            await part.refresh()
        }
    }

    /// The loaded content: the parts that have something to show, or the empty state.
    ///
    /// - Parameter page: The parts delivered so far.
    /// - Returns: The content.
    @ViewBuilder
    private func content(_ page: RadioPage) -> some View {
        let stations = page.stations?.items.compactMap { item -> Station? in
            if case .station(let station) = item { return station }
            return nil
        }
        let recent = (page.recent ?? []).compactMap { $0.kind == .station ? $0.station : nil }
        let genres = page.genres ?? []
        let loaded = page.stations != nil && page.recent != nil && page.genres != nil
        if loaded, stations?.isEmpty ?? true, recent.isEmpty, genres.isEmpty {
            emptyView
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    if let stations, !stations.isEmpty {
                        stationShelf(
                            title: HomeText.title(.recommendedStations),
                            route: .homeList(.recommendedStations),
                            stations: stations
                        )
                    } else if page.stations == nil, part.refreshError == nil {
                        HomeShelfPlaceholder(section: .recommendedStations)
                    }
                    if !recent.isEmpty {
                        stationShelf(
                            title: HomeText.title(.recentlyPlayed),
                            route: .homeList(.recentlyPlayed),
                            stations: recent
                        )
                    }
                    if !genres.isEmpty {
                        genresSection(genres)
                    }
                }
                .padding(.top, 12)
            }
            .pageBottomSpace()
            .refreshable {
                await session.reconnectIfNeeded()
                await part.refresh()
            }
        }
    }

    /// The empty Radio tab: nothing to show yet.
    private var emptyView: some View {
        ContentUnavailableView {
            Label {
                Text("No Stations Yet", bundle: #bundle)
            } icon: {
                Image(systemName: "dot.radiowaves.left.and.right")
            }
        } description: {
            Text("Stations built from what you listen to show up here.", bundle: #bundle)
        }
    }

    /// One horizontal shelf of station cards.
    ///
    /// - Parameters:
    ///   - title: The shelf title.
    ///   - route: The page the title opens.
    ///   - stations: The station cards.
    /// - Returns: The shelf.
    private func stationShelf(title: String, route: Route, stations: [Station]) -> some View {
        Shelf(title: title, route: route) {
            ForEach(stations) { station in
                StationCard(session: session, station: station)
            }
        }
    }

    /// The Genres section: the common top-level genres as a grid, with ways to
    /// see every genre.
    ///
    /// - Parameter genres: The stored genres.
    /// - Returns: The section.
    private func genresSection(_ genres: [Genre]) -> some View {
        VStack(alignment: .leading, spacing: ShelfHeader.contentSpacing) {
            HStack {
                Text("Genres", bundle: #bundle)
                    .font(.title3)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    router.open(.genres)
                } label: {
                    HStack(spacing: 4) {
                        Text("See All", bundle: #bundle)
                            .font(.subheadline)
                        Image(systemName: "chevron.right")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("radio.genres.all")
            }
            .padding(.horizontal)
            GenreGrid(session: session, cards: GenreCatalog.topLevel(in: genres))
            Button {
                router.open(.genres)
            } label: {
                Text("See All Genres", bundle: #bundle)
            }
            .secondaryPill()
            .padding(.horizontal, 16)
        }
    }
}

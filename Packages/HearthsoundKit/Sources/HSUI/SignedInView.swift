// SPDX-License-Identifier: MPL-2.0
// SignedInView: the tab shell, its router, routes and the shared navigation chrome.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// One tab of the signed-in shell.
enum AppTab: Hashable {
    /// Home shelves.
    case home
    /// Radio stations and genres.
    case radio
    /// The library lists.
    case library
    /// Search.
    case search
}

/// One pushed screen in a tab's navigation stack.
enum Route: Hashable {
    /// The library's playlists list.
    case playlists
    /// The library's artists list.
    case artists
    /// The library's albums grid.
    case albums
    /// The library's songs screen.
    case songs
    /// The liked shelves and liked songs.
    case liked
    /// The songs and albums the server is fetching.
    case fetches
    /// The playlists, albums and songs downloaded to the phone.
    case downloaded
    /// Every downloaded song.
    case downloadedSongs
    /// All liked albums.
    case likedAlbums
    /// All liked artists.
    case likedArtists
    /// One album's page.
    case album(String)
    /// One artist's page.
    case artist(String)
    /// One playlist's page.
    case playlist(String)
    /// An artist's full top songs list.
    case topSongs(artistID: String, name: String)
    /// One Home section's full list.
    case homeList(HomeSection)
    /// Every genre in the library, from the Radio tab.
    case genres
    /// One search kind's full list for a query.
    case search(SearchKind, String)
}

/// The selected tab, the per-tab navigation stacks and the one way to push.
@MainActor
@Observable
final class Router {
    /// The selected tab.
    var tab: AppTab = .home
    /// Whether the full player is shown, over the tabs.
    var showsPlayer = false
    /// The pushed routes of each tab.
    var paths: [AppTab: [Route]] = [:]
    /// What the Add to Playlist sheet adds, when it is shown.
    var addition: PlaylistAddition?
    /// How many sheets are open that must close before Sign In can show.
    var openSheets = 0

    /// The navigation path of one tab.
    ///
    /// - Parameter tab: The tab.
    /// - Returns: A binding to the tab's pushed routes.
    func path(for tab: AppTab) -> Binding<[Route]> {
        Binding(
            get: { self.paths[tab, default: []] },
            set: { self.paths[tab] = $0 }
        )
    }

    /// Pushes one route on the selected tab, closing the player first.
    ///
    /// A route already on top is not pushed again, so a double tap on a card
    /// does not open the same page twice.
    ///
    /// - Parameter route: The route to push.
    func open(_ route: Route) {
        showsPlayer = false
        if paths[tab]?.last == route { return }
        paths[tab, default: []].append(route)
    }

    /// Removes a route from every tab's stack, as after deleting the item.
    ///
    /// - Parameter route: The route to remove.
    func remove(_ route: Route) {
        for tab in paths.keys {
            paths[tab]?.removeAll { $0 == route }
        }
    }
}

/// The signed-in container: the Home, Radio, Library and Search tabs, the router and
/// the re-authentication sheet.
struct SignedInView: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var router = Router()
    @Namespace private var playerNamespace
    @State private var playerCovering = false

    /// The tab view, or the update notice with the account button.
    var body: some View {
        Group {
            if session.requiresUpdate {
                updateView
            } else {
                tabs
            }
        }
        .environment(router)
        .sensoryFeedback(.impact(weight: .light), trigger: session.queueAdditionCount)
        .fullScreenCover(isPresented: playerShown, onDismiss: {
            playerCovering = false
            router.showsPlayer = false
        }) {
            PlayerView(session: session)
                .environment(router)
                .navigationTransition(.zoom(sourceID: "player", in: playerNamespace))
                .onAppear {
                    playerCovering = true
                }
        }
        .sheet(isPresented: signInPresented) {
            if let model = session.reauthentication {
                NavigationStack {
                    SignInView(model: model, onCancel: session.cancelReauthentication)
                }
            }
        }
        .onChange(of: session.reauthentication != nil) { _, needed in
            if needed {
                router.addition = nil
            }
        }
        .sheet(item: additionOverTabs) { addition in
            AddToPlaylistSheet(session: session, addition: addition)
                .environment(router)
        }
    }

    /// What the Add to Playlist sheet adds while the player is not covering the tabs; the player shows its own.
    private var additionOverTabs: Binding<PlaylistAddition?> {
        Binding(
            get: { playerCovering ? nil : router.addition },
            set: { router.addition = $0 }
        )
    }

    /// The four tabs, each with its own navigation stack.
    private var tabs: some View {
        TabView(selection: $router.tab) {
            Tab(value: AppTab.home) {
                stack(.home) {
                    HomeScreen(session: session)
                }
            } label: {
                Label {
                    Text("Home", bundle: #bundle)
                } icon: {
                    Image(systemName: "house")
                }
            }
            Tab(value: AppTab.radio) {
                stack(.radio) {
                    RadioScreen(session: session)
                }
            } label: {
                Label {
                    Text("Radio", bundle: #bundle)
                } icon: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                }
            }
            Tab(value: AppTab.library) {
                stack(.library) {
                    LibraryScreen(session: session)
                }
            } label: {
                Label {
                    Text("Library", bundle: #bundle)
                } icon: {
                    Image(systemName: "square.stack")
                }
            }
            Tab(value: AppTab.search, role: .search) {
                stack(.search) {
                    SearchScreen(session: session)
                }
            }
        }
        .tabViewBottomAccessory(isEnabled: !session.playback.queue.isEmpty) {
            if let song = session.playback.currentQueueSong {
                MiniPlayer(session: session, song: song, namespace: playerNamespace)
            }
        }
    }

    /// One tab's navigation stack with the shared destinations.
    private func stack<Root: View>(
        _ tab: AppTab,
        @ViewBuilder root: () -> Root
    ) -> some View {
        NavigationStack(path: router.path(for: tab)) {
            root()
                .navigationDestination(for: Route.self) { route in
                    destination(route)
                }
        }
    }

    /// The screen of one route.
    @ViewBuilder
    private func destination(_ route: Route) -> some View {
        switch route {
        case .playlists:
            PlaylistsScreen(session: session)
        case .artists:
            ArtistsScreen(session: session)
        case .albums:
            AlbumsScreen(session: session)
        case .songs:
            SongsScreen(session: session)
        case .liked:
            LikedScreen(session: session)
        case .fetches:
            FetchesScreen(session: session)
        case .downloaded:
            DownloadedScreen(session: session)
        case .downloadedSongs:
            DownloadedSongsScreen(session: session)
        case .likedAlbums:
            LikedAlbumsScreen(session: session)
        case .likedArtists:
            LikedArtistsScreen(session: session)
        case .album(let id):
            AlbumScreen(session: session, albumID: id)
        case .artist(let id):
            ArtistScreen(session: session, artistID: id)
        case .playlist(let id):
            PlaylistScreen(session: session, playlistID: id)
        case .topSongs(let artistID, let name):
            TopSongsScreen(session: session, artistID: artistID, name: name)
        case .homeList(let section):
            HomeListScreen(session: session, section: section)
        case .genres:
            GenresScreen(session: session)
        case .search(let kind, let query):
            SearchListScreen(session: session, kind: kind, query: query)
        }
    }

    /// The update notice with the account button, in place of the tabs.
    private var updateView: some View {
        NavigationStack {
            ContentUnavailableView {
                Label {
                    Text("Update the app", bundle: #bundle)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                Text(StatusMessage.appTooOld.text)
            }
            .sessionChrome(session)
        }
    }

    /// Whether the full player is shown: the router wants it, and nothing it cannot cover is happening.
    ///
    /// The player closes when re-authentication starts, when an update is required and when the queue
    /// empties, so the Sign In sheet never has to open over it.
    private var playerShown: Binding<Bool> {
        Binding(
            get: {
                router.showsPlayer
                    && session.reauthentication == nil
                    && !session.requiresUpdate
                    && !session.playback.queue.isEmpty
            },
            set: { router.showsPlayer = $0 }
        )
    }

    /// Whether the sign-in sheet is shown: re-authentication is wanted and the player cover is not on screen.
    ///
    /// The sheet waits for the cover's dismissal, because one view cannot present two modals at once.
    /// Dismissing the sheet by hand cancels re-authentication.
    private var signInPresented: Binding<Bool> {
        Binding(
            get: { session.reauthentication != nil && !playerCovering && router.openSheets == 0 },
            set: { presented in
                if !presented, session.reauthentication != nil {
                    session.cancelReauthentication()
                }
            }
        )
    }
}

/// Adds the account button and its sheet to a root screen's toolbar.
private struct SessionChrome: ViewModifier {
    let session: SessionModel
    @State private var showAccount = false

    /// The content with the account toolbar button.
    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAccount = true
                    } label: {
                        Image(systemName: "person.crop.circle")
                    }
                    .accessibilityLabel(Text("Settings", bundle: #bundle))
                    .accessibilityIdentifier("account.button")
                }
            }
            .sheet(isPresented: $showAccount) {
                AccountView(session: session)
                    .yieldsToSignIn(session)
            }
    }
}

/// Shows the connection status as the navigation subtitle when not online.
private struct ConnectionChrome: ViewModifier {
    let session: SessionModel

    /// The content with the status subtitle.
    func body(content: Content) -> some View {
        content.navigationSubtitle(session.connectionStatusText)
    }
}

/// The connection status in words, or an empty string while online.
fileprivate extension SessionModel {
    var connectionStatusText: String {
        switch connectionStatus {
        case .online, .checking:
            return ""
        case .offline:
            return String(localized: "Offline", bundle: #bundle)
        case .unreachable:
            return String(localized: "Server Not Reachable", bundle: #bundle)
        }
    }
}

/// Puts a large leading title in a tab root's bar and removes the system title
/// so it never shrinks to a centered copy on scroll.
private struct TabRootTitle: ViewModifier {
    let title: Text
    let session: SessionModel

    /// The content with the leading heading.
    func body(content: Content) -> some View {
        content
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    TabRootHeading(title: title, status: session.connectionStatusText)
                }
                .sharedBackgroundVisibility(.hidden)
            }
    }
}

/// The large bold title of a tab root, with the connection status beside it.
private struct TabRootHeading: View {
    let title: Text
    let status: String

    /// The heading.
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            title
                .font(.largeTitle)
                .fontWeight(.bold)
                .lineLimit(1)
                .fixedSize()
            if !status.isEmpty {
                Text(verbatim: status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityShowsLargeContentViewer()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// Adds the account button and its sheet to a tab root's toolbar.
    ///
    /// - Parameter session: The signed-in session.
    /// - Returns: The view with the account button.
    func sessionChrome(_ session: SessionModel) -> some View {
        modifier(SessionChrome(session: session))
    }

    /// Shows Offline or Server Not Reachable under the title when the server
    /// is not online.
    ///
    /// - Parameter session: The signed-in session.
    /// - Returns: The view with the status subtitle.
    func connectionStatus(_ session: SessionModel) -> some View {
        modifier(ConnectionChrome(session: session))
    }

    /// Puts a large leading title in a tab root's bar, with the connection
    /// status beside it.
    ///
    /// - Parameters:
    ///   - title: The tab's title.
    ///   - session: The signed-in session.
    /// - Returns: The view with the leading title.
    func tabRootTitle(_ title: Text, session: SessionModel) -> some View {
        modifier(TabRootTitle(title: title, session: session))
    }
}

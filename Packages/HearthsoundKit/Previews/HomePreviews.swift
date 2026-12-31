// SPDX-License-Identifier: MPL-2.0
// HomePreviews: the Home tab in each state, Customize Home, and the lists opened from Home's shelves.
import Foundation
import HSModel
import HSScreens
import HSStore
import SwiftUI
@testable import HSUI

/// The states of the Home tab.
enum HomeScene: String, PreviewScene {
    /// The first load, with placeholder shelves.
    case loading = "Loading"
    /// Every shown section has content.
    case filled = "Filled"
    /// Nothing was stored yet.
    case empty = "Empty"
    /// The server did not answer.
    case failed = "Failed"
    /// Stored content with the server unreachable, with the status line under the title.
    case serverNotReachable = "Server Not Reachable"
    /// Recently Played led by an artist card next to a long-titled album, a playlist and an album.
    case artistFirst = "Artist First"

    /// How the server behaves.
    var server: PreviewServer {
        (self == .failed || self == .serverNotReachable) ? .unreachable : .silent
    }

    /// Whether the session refreshes itself as after a real sign-in.
    var starts: Bool {
        self == .failed || self == .serverNotReachable
    }

    /// Stores the content the screen shows.
    var fill: @MainActor (LibraryStore) async -> Void {
        switch self {
        case .filled, .serverNotReachable:
            return Samples.filledHome
        case .artistFirst:
            return Samples.artistFirstHome
        case .empty:
            return Samples.emptyHome
        case .loading, .failed:
            return { _ in }
        }
    }
}

#Preview("Home", arguments: HomeScene.allCases) { scene in
    PreviewSession(server: scene.server, starts: scene.starts, fill: scene.fill) { HomeScreen(session: $0) }
}

#Preview("Customize Home") {
    PreviewSession(server: .silent, fill: Samples.filledHome) { session in
        CustomizeHomeView(model: session.home)
    }
}

/// The states of the full list of one Home section.
enum HomeListScene: String, PreviewScene {
    /// The Recently Played list with albums, an artist and playlists.
    case recentlyPlayed = "Recently Played"
    /// An album section's full grid.
    case albums = "Albums"
    /// The generated playlists list.
    case generatedPlaylists = "Generated Playlists"
    /// A song section's full list.
    case songs = "Songs"
    /// The first load.
    case loading = "Loading"
    /// Nothing was stored yet.
    case empty = "Empty"
    /// The server did not answer.
    case failed = "Failed"

    /// The section whose list is shown.
    var section: HomeSection {
        switch self {
        case .albums, .loading:
            return .recommendedAlbums
        case .generatedPlaylists:
            return .generatedPlaylists
        case .songs:
            return .likedSongs
        case .recentlyPlayed, .empty, .failed:
            return .recentlyPlayed
        }
    }

    /// How the server behaves.
    var server: PreviewServer {
        self == .failed ? .unreachable : .silent
    }

    /// Whether the session refreshes itself as after a real sign-in.
    var starts: Bool {
        self == .failed
    }

    /// Stores the content the list shows.
    var fill: @MainActor (LibraryStore) async -> Void {
        let section = self.section
        switch self {
        case .recentlyPlayed, .albums, .generatedPlaylists, .songs:
            return { library in await Samples.filledHomeList(library, section: section) }
        case .empty:
            return { library in await Samples.emptyHomeList(library, section: section) }
        case .loading, .failed:
            return { _ in }
        }
    }
}

#Preview("Home List", arguments: HomeListScene.allCases) { scene in
    PreviewSession(server: scene.server, starts: scene.starts, fill: scene.fill) { session in
        HomeListScreen(session: session, section: scene.section)
    }
}

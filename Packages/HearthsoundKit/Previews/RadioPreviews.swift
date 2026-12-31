// SPDX-License-Identifier: MPL-2.0
// RadioPreviews: the Radio tab in each state.
import Foundation
import HSModel
import HSScreens
import HSStore
import HSTestSupport
import SwiftUI
@testable import HSUI

/// The states of the Radio tab.
enum RadioScene: String, PreviewScene {
    /// The first load: the Recommended Stations title over placeholder cards.
    case loading = "Loading"
    /// Recommended stations, recently played stations and genres.
    case filled = "Filled"
    /// The first station card is starting.
    case starting = "Starting"
    /// Nothing is stored.
    case empty = "Empty"
    /// The server did not answer and nothing is stored.
    case failed = "Failed"
    /// Stored content with the server unreachable.
    case offline = "Offline"

    /// How the server behaves.
    var server: PreviewServer {
        switch self {
        case .failed, .offline: return .unreachable
        default: return .silent
        }
    }

    /// Whether the session refreshes itself as after a real sign-in.
    var starts: Bool {
        self == .failed || self == .offline
    }

    /// Stores the content the screen shows.
    var fill: @MainActor (LibraryStore) async -> Void {
        switch self {
        case .filled, .starting, .offline:
            return { library in
                await library.replacePage(
                    HomeShelf(items: Samples.stations.map { .station($0) }),
                    key: .home(.recommendedStations)
                )
                await library.replaceRecent(Samples.recentItems)
                await library.replacePage(Samples.genres, key: .genres)
            }
        case .empty:
            return { library in
                await library.replacePage(HomeShelf(), key: .home(.recommendedStations))
                await library.replaceRecent([])
                await library.replacePage([Genre](), key: .genres)
            }
        case .loading, .failed:
            return { _ in }
        }
    }

    /// Starts a station where the scene shows a spinner.
    var prepare: @MainActor (SessionModel, FakeEngine) async -> Void {
        switch self {
        case .starting:
            return { session, _ in
                Task { await session.stations.start(.track("tr_1")) }
                await SamplePlayback.waitUntil { session.stations.starting == .track("tr_1") }
            }
        default:
            return { _, _ in }
        }
    }
}

#Preview("Radio", arguments: RadioScene.allCases) { scene in
    PreviewSession(server: scene.server, starts: scene.starts, fill: scene.fill, prepare: scene.prepare) { session in
        RadioScreen(session: session)
    }
}

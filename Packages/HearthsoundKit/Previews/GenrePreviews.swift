// SPDX-License-Identifier: MPL-2.0
// GenrePreviews: the All Genres screen, the genre card in each state and all sixteen palettes.
import Foundation
import HSModel
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

#Preview("All Genres", arguments: LibraryListScene.allCases) { scene in
    PreviewSession(
        server: scene.server,
        starts: scene.starts,
        fill: scene.fill(filled: Samples.filledGenres, empty: Samples.emptyGenres)
    ) { GenresScreen(session: $0) }
}

/// The states of one genre card.
enum GenreCardScene: String, PreviewScene {
    /// A card that is not playing.
    case idle = "Idle"
    /// A station whose start is still running.
    case starting = "Starting"
    /// A station that plays.
    case playing = "Playing"
    /// A station whose start failed.
    case failed = "Failed"

    /// The genre the card shows.
    static let genre = Genre(name: "rock", songCount: 600, albumCount: 120)

    /// The title the card shows.
    static let title = "Rock"

    /// How the server behaves.
    var server: PreviewServer {
        switch self {
        case .starting:
            return .silent
        case .failed:
            return .answering { request in
                if request.path.hasSuffix("/api/v1/radio") {
                    return SampleServer.json(
                        "{\"type\":\"https://hearthsound.app/problems/radio-unavailable\",\"title\":\"Unavailable\",\"status\":503,\"code\":\"radio-unavailable\"}",
                        status: 503
                    )
                }
                return SampleServer.answer(request)
            }
        case .playing:
            return .answering { request in
                if request.path.hasSuffix("/api/v1/radio") {
                    return SampleServer.radioStart(
                        kind: "genre",
                        title: GenreCardScene.title,
                        seedID: "",
                        genre: GenreCardScene.genre.name,
                        numbers: [1, 2, 4]
                    )
                }
                return SampleServer.answer(request)
            }
        case .idle:
            return .sample
        }
    }

    /// Prepares the card's state once the session exists.
    var prepare: @MainActor (SessionModel, FakeEngine) async -> Void {
        let seed = StationSeed.foldedGenre(GenreCardScene.genre.name)
        switch self {
        case .idle:
            return { _, _ in }
        case .starting:
            return { session, _ in
                Task { await session.stations.start(seed) }
                await SamplePlayback.waitUntil { session.stations.isStarting(seed) }
            }
        case .playing:
            return { session, engine in
                await SamplePlayback.startStation(session, engine, seed: seed, at: 55)
            }
        case .failed:
            return { session, _ in
                await session.stations.start(seed)
                await SamplePlayback.waitUntil { session.stations.failures[seed.key] != nil }
            }
        }
    }
}

#Preview("Genre Card", arguments: GenreCardScene.allCases) { scene in
    PreviewSession(chrome: .none, server: scene.server, prepare: scene.prepare) { session in
        GenreCard(
            session: session,
            title: GenreCardScene.title,
            genre: GenreCardScene.genre
        )
        .frame(width: 170)
        .padding(24)
    }
}

/// One palette as a tile of its five colors.
private struct GenrePalettePreview: View {
    /// The palette index.
    let index: Int

    /// The tile.
    var body: some View {
        let colors = GenrePalette.colors(for: index)
        ZStack(alignment: .topLeading) {
            colors[0]
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "\(index)")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                HStack(spacing: 6) {
                    Circle().fill(colors[1]).frame(width: 18, height: 18)
                    Circle().fill(colors[2]).frame(width: 18, height: 18)
                    Circle().fill(colors[3]).frame(width: 18, height: 18)
                    Circle().fill(colors[4]).frame(width: 18, height: 18)
                }
            }
            .padding(8)
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(.rect(cornerRadius: 10))
    }
}

#Preview("Genre Palettes") {
    ScrollView {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 12)], spacing: 12) {
            ForEach(0..<GenreArt.paletteCount, id: \.self) { index in
                GenrePalettePreview(index: index)
            }
        }
        .padding(16)
    }
}

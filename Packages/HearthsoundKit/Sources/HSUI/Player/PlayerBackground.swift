// SPDX-License-Identifier: MPL-2.0
// PlayerBackground: the blurred cover and system material behind the player.
import Foundation
import HSModel
import HSScreens
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The full-screen background of the player: the song's cover blurred under a
/// system material, or the plain system background when it has no cover.
struct PlayerBackground: View {
    /// The signed-in session, for the artwork loader.
    let session: SessionModel
    /// The song whose cover fills the background.
    let song: Song
    /// Called with the background's frame in the global coordinate space.
    var onFrame: (CGRect) -> Void = { _ in }

    /// The background.
    var body: some View {
        PlayerBackgroundFill(session: session, song: song)
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                onFrame(frame)
            }
            .ignoresSafeArea()
    }
}

/// The blurred cover and system material the player draws behind its content.
struct PlayerBackgroundFill: View {
    /// The signed-in session, for the artwork loader.
    let session: SessionModel
    /// The song whose cover fills the background.
    let song: Song

    /// The fill.
    var body: some View {
        ZStack {
            plainBackground
            if song.hasImage {
                GeometryReader { proxy in
                    let side = max(proxy.size.width, proxy.size.height)
                    ArtworkView(
                        id: song.artworkID,
                        symbol: "music.note",
                        loader: session.artwork,
                        pixelSize: 96,
                        side: side
                    )
                    .frame(width: side, height: side)
                    .blur(radius: 48, opaque: true)
                    .scaleEffect(1.3)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()
                }
                Rectangle()
                    .fill(.regularMaterial)
            }
        }
        .accessibilityHidden(true)
    }

    /// The plain system background under the cover.
    private var plainBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }
}

/// The part of the player background behind one view, so a queue header covers
/// the songs scrolling beneath it with the same background.
struct PlayerBackgroundSlice: View {
    /// The signed-in session, for the artwork loader.
    let session: SessionModel
    /// The song whose cover fills the background.
    let song: Song
    /// The full-screen frame of the player background in the global coordinate space.
    let full: CGRect

    /// The slice.
    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            PlayerBackgroundFill(session: session, song: song)
                .frame(width: full.width, height: full.height)
                .offset(x: full.minX - origin.x, y: full.minY - origin.y)
        }
        .clipped()
    }
}

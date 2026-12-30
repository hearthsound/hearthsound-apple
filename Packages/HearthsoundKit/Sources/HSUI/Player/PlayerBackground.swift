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

    /// The background.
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
        .ignoresSafeArea()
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

// SPDX-License-Identifier: MPL-2.0
// PlayerLayout: the side margin of the player, and the fade at the edges of the panels that scroll in it.
import SwiftUI

/// The measures shared by the player and its panels.
enum PlayerLayout {
    /// The space between the player's content and the sides of the screen.
    ///
    /// The lyrics and the queue bring it themselves: their scroll views reach the sides of the screen, so the
    /// scroll bar stays clear of the content.
    static let margin: CGFloat = 24
    /// The height over which the content of a panel fades out at its edge.
    static let fade: CGFloat = 28
}

extension View {
    /// Fades the content of a scroll view out at its top, its bottom or both.
    ///
    /// - Parameters:
    ///   - edges: The edges to fade.
    ///   - length: The height of the fade.
    /// - Returns: The masked view.
    func fadesAtEdges(_ edges: VerticalEdge.Set, length: CGFloat = PlayerLayout.fade) -> some View {
        mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: edges.contains(.top) ? length : 0)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: edges.contains(.bottom) ? length : 0)
            }
        }
    }
}

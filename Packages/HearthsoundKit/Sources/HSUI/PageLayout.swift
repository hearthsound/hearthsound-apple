// SPDX-License-Identifier: MPL-2.0
// PageLayout: the space every page leaves below its last item.
import SwiftUI

/// The space at the end of every page.
enum PageEndLayout {
    /// The space a page adds below its last item, on top of the tab bar and mini player.
    static let space: CGFloat = 24
    /// The inset a plain list row already adds below its content.
    static let listRowInset: CGFloat = 14
}

extension View {
    /// Leaves the space every page has below its last item, on top of the tab bar and mini player.
    ///
    /// - Parameter endsWithListRow: Whether the last item is a list row, which brings its own inset.
    /// - Returns: The view with the bottom content margin set.
    func pageBottomSpace(endsWithListRow: Bool = false) -> some View {
        contentMargins(
            .bottom,
            endsWithListRow ? PageEndLayout.space - PageEndLayout.listRowInset : PageEndLayout.space,
            for: .scrollContent
        )
    }
}

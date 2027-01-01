// SPDX-License-Identifier: MPL-2.0
// PageLayout: the space every page leaves below its last item, and the insets of a row on a page that is not a list.
import SwiftUI

/// The space at the end of every page.
enum PageEndLayout {
    /// The space a page adds below its last item, on top of the tab bar and mini player.
    static let space: CGFloat = 24
    /// The inset a plain list row already adds below its content.
    static let listRowInset: CGFloat = 14
}

/// The insets and least height of a row on a page that is not a list.
enum PageRowLayout {
    /// The inset at both sides of a row.
    static let horizontal: CGFloat = 16
    /// The inset above and below a row.
    static let vertical: CGFloat = 15
    /// The least height of a row.
    static let minHeight: CGFloat = 52
}

extension View {
    /// Gives a view the insets and least height of a plain list row, for rows on a page that is not a list.
    ///
    /// - Parameter horizontal: The inset at both sides of the row.
    /// - Returns: The view with the row's padding and least height.
    func pageRow(horizontal: CGFloat = PageRowLayout.horizontal) -> some View {
        padding(.horizontal, horizontal)
            .padding(.vertical, PageRowLayout.vertical)
            .frame(maxWidth: .infinity, minHeight: PageRowLayout.minHeight, alignment: .leading)
    }

    /// Draws the line under a row on a page that is not a list.
    ///
    /// - Parameters:
    ///   - isShown: Whether the line is drawn; false under the last row of a group.
    ///   - leading: Where the line starts, inset from the leading edge.
    ///   - trailing: Where the line ends, inset from the trailing edge.
    /// - Returns: The view with the line at its bottom edge.
    func pageRowSeparator(
        _ isShown: Bool,
        leading: CGFloat = PageRowLayout.horizontal,
        trailing: CGFloat = PageRowLayout.horizontal
    ) -> some View {
        overlay(alignment: .bottom) {
            if isShown {
                Divider()
                    .padding(.leading, leading)
                    .padding(.trailing, trailing)
            }
        }
    }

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

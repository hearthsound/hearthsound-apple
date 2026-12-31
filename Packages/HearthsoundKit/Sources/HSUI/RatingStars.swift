// SPDX-License-Identifier: MPL-2.0
// RatingStars: the rating entry and the star row in song, album and artist menus.
import Foundation
import HSDesign
import SwiftUI

/// The rating entry of a song, album or artist menu: it shows the rating and
/// opens the row of stars behind it.
///
/// The entry is a submenu because iOS draws separator lines only next to
/// entries, not next to a row of five stars.
struct RatingMenu: View {
    /// The rating shown, from 0 to 5.
    let rating: Int
    /// Called with the tapped star, from 1 to 5.
    let onRate: (Int) -> Void

    /// The entry, with the star row behind it.
    var body: some View {
        Menu {
            RatingStars(rating: rating, onRate: onRate)
        } label: {
            Label {
                Text(rating > 0 ? "Rating: \(rating) of 5" : "Rating", bundle: #bundle)
            } icon: {
                Image(systemName: rating > 0 ? "star.fill" : "star")
            }
        }
    }
}

/// A horizontal row of five stars for rating a song, album or artist inside a
/// menu.
///
/// A star fills when it is at or below the rating and the rest stay outlines.
/// Tapping a star passes its number to `onRate` and closes the menu; the
/// actions decide whether that clears the rating or sets it.
private struct RatingStars: View {
    /// The rating shown, from 0 to 5.
    let rating: Int
    /// Called with the tapped star, from 1 to 5.
    let onRate: (Int) -> Void

    /// The five stars in a palette control group.
    var body: some View {
        ControlGroup {
            ForEach(1...5, id: \.self) { star in
                Button {
                    onRate(star)
                } label: {
                    Label {
                        Text("\(star) stars", bundle: #bundle)
                    } icon: {
                        Image(systemName: star <= rating ? "star.fill" : "star")
                    }
                }
                .tint(star <= rating ? Color.hsRunning : Color.secondary)
                .accessibilityAddTraits(star == rating ? [.isSelected] : [])
            }
        }
        .controlGroupStyle(.palette)
        .paletteSelectionEffect(.custom)
        .menuActionDismissBehavior(.enabled)
    }
}

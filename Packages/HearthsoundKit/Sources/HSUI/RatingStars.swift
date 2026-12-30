// SPDX-License-Identifier: MPL-2.0
// RatingStars: the star rating row in song, album and artist menus.
import Foundation
import HSDesign
import SwiftUI

/// A horizontal row of five stars for rating a song, album or artist inside a
/// menu.
///
/// A star fills when it is at or below the rating and the rest stay outlines.
/// Tapping a star rates the entity that many, or clears the rating when it is
/// the current one.
struct RatingStars: View {
    /// The rating shown, from 0 to 5.
    let rating: Int
    /// Called with the new rating, or 0 to clear it.
    let onRate: (Int) -> Void

    /// The five stars in a palette control group.
    var body: some View {
        ControlGroup {
            ForEach(1...5, id: \.self) { star in
                Button {
                    onRate(star == rating ? 0 : star)
                } label: {
                    Label {
                        Text("\(star) stars", bundle: #bundle)
                    } icon: {
                        Image(systemName: star <= rating ? "star.fill" : "star")
                    }
                }
                .tint(star <= rating ? Color.hsRunning : Color.secondary)
                .accessibilityAddTraits(star <= rating ? [.isSelected] : [])
            }
        }
        .controlGroupStyle(.palette)
        .paletteSelectionEffect(.custom)
    }
}

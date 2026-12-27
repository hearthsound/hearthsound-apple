// SPDX-License-Identifier: MPL-2.0
// HSDesign: semantic colors shared by every Hearthsound screen.
import SwiftUI

/// Semantic colors backed by the asset catalog, so the system resolves light,
/// dark and increased-contrast variants and the user's accent choice.
extension Color {
    /// Text and symbols drawn on top of the accent color.
    public static var hsOnAccent: Color {
        Color("OnAccent", bundle: .module)
    }

    /// Accent for running status and the main action background.
    public static var hsRunning: Color {
        Color("AccentColor", bundle: .module)
    }

    /// Failure and error states.
    public static var hsFailed: Color {
        .red
    }

    /// Secondary, quiet text.
    public static var hsQuiet: Color {
        .secondary
    }
}

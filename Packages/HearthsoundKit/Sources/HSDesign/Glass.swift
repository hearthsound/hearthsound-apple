// SPDX-License-Identifier: MPL-2.0
// HSDesign: the only place in the app that applies custom Liquid Glass.
import SwiftUI

/// Groups neighboring glass controls so they share one effect container.
public struct GlassControlGroup<Content: View>: View {
    private let content: Content

    /// Creates a group around the given controls.
    /// - Parameter content: The controls shown together in one glass container.
    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    /// Renders the content inside a `GlassEffectContainer`.
    public var body: some View {
        GlassEffectContainer { content }
    }
}

extension View {
    /// Applies the interactive capsule glass used by floating secondary controls.
    /// - Returns: The view with the interactive capsule glass effect.
    public func floatingControlGlass() -> some View {
        glassEffect(.regular.interactive(), in: .capsule)
    }
}

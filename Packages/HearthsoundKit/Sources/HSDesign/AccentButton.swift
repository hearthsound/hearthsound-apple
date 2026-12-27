// SPDX-License-Identifier: MPL-2.0
// AccentButton: a prominent action button using the accent color as a fill only.
import SwiftUI

/// A prominent action button that fills with the accent color and keeps its
/// label legible in every appearance.
public struct AccentButton: View {
    private let title: Text
    private let action: () -> Void

    /// Creates an accent-filled button.
    ///
    /// - Parameters:
    ///   - title: The button label.
    ///   - action: The action run when the button is tapped.
    public init(_ title: Text, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    /// The bordered prominent button using the running accent fill.
    public var body: some View {
        Button(action: action) {
            AccentButtonLabel(title: title)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color.hsRunning)
    }
}

/// The label inside an accent button, which adapts its text color when disabled.
private struct AccentButtonLabel: View {
    let title: Text

    @Environment(\.isEnabled) private var isEnabled

    /// The label with accent-contrast text, or secondary text when disabled.
    var body: some View {
        title.foregroundStyle(isEnabled ? Color.hsOnAccent : Color.secondary)
    }
}

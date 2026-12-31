// SPDX-License-Identifier: MPL-2.0
// AccentButton: a prominent action button using the accent color as a fill only.
import SwiftUI

/// A prominent action button that fills with the accent color and keeps its
/// label legible in every appearance.
public struct AccentButton: View {
    private let title: Text
    private let systemImage: String?
    private let isBusy: Bool
    private let action: () -> Void

    /// Creates an accent-filled button.
    ///
    /// - Parameters:
    ///   - title: The button label.
    ///   - systemImage: The SF Symbol before the label, when any.
    ///   - isBusy: Whether a small progress spinner shows before the label.
    ///   - action: The action run when the button is tapped.
    public init(
        _ title: Text,
        systemImage: String? = nil,
        isBusy: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.isBusy = isBusy
        self.action = action
    }

    /// The bordered prominent button using the running accent fill.
    public var body: some View {
        Button(action: action) {
            AccentButtonLabel(title: title, systemImage: systemImage, isBusy: isBusy)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color.hsRunning)
    }
}

/// The label inside an accent button, which adapts its text color when disabled.
private struct AccentButtonLabel: View {
    let title: Text
    let systemImage: String?
    let isBusy: Bool

    @Environment(\.isEnabled) private var isEnabled

    /// The label with accent-contrast text, or secondary text when disabled.
    var body: some View {
        Group {
            if isBusy {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(isEnabled ? Color.hsOnAccent : Color.secondary)
                    title
                }
            } else if let systemImage {
                Label {
                    title
                } icon: {
                    Image(systemName: systemImage)
                }
            } else {
                title
            }
        }
        .foregroundStyle(isEnabled ? Color.hsOnAccent : Color.secondary)
    }
}

extension View {
    /// Makes a prominent button span the available width as a pill.
    ///
    /// - Returns: The button styled as a full-width primary pill.
    public func primaryPill() -> some View {
        controlSize(.extraLarge)
            .buttonSizing(.flexible)
            .buttonBorderShape(.capsule)
            .font(.title3.weight(.semibold))
    }

    /// Makes a bordered button span the available width as a pill.
    ///
    /// - Returns: The button styled as a full-width secondary pill.
    public func secondaryPill() -> some View {
        buttonStyle(.bordered)
            .controlSize(.large)
            .buttonSizing(.flexible)
            .buttonBorderShape(.capsule)
    }
}

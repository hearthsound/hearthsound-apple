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
    ///   - isBusy: Whether a small progress spinner replaces the label.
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
        .busyAccessibility(title, isBusy: isBusy)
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
        BusyLabel(isBusy: isBusy) {
            if let systemImage {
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
        .tint(isEnabled ? Color.hsOnAccent : Color.secondary)
    }
}

/// A label that fades out and shows a small progress spinner in its place
/// while busy, keeping the same size.
public struct BusyLabel<Content: View>: View {
    private let isBusy: Bool
    private let content: Content

    /// Creates a busy label.
    ///
    /// - Parameters:
    ///   - isBusy: Whether the spinner shows in place of the content.
    ///   - content: The content shown while not busy.
    public init(isBusy: Bool, @ViewBuilder content: () -> Content) {
        self.isBusy = isBusy
        self.content = content()
    }

    /// The content, or a spinner over the same space, crossfading when busy changes.
    public var body: some View {
        content
            .opacity(isBusy ? 0 : 1)
            .overlay {
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isBusy)
    }
}

extension View {
    /// Names a button whose label is a ``BusyLabel``, and tells VoiceOver while it is busy.
    ///
    /// - Parameters:
    ///   - title: The name of the button.
    ///   - isBusy: Whether the button's action is running.
    /// - Returns: The button with its name and state.
    public func busyAccessibility(_ title: Text, isBusy: Bool) -> some View {
        accessibilityLabel(title)
            .accessibilityValue(isBusy ? Text("In progress", bundle: #bundle) : Text(verbatim: ""))
    }

    /// Makes a prominent button span the available width as a pill.
    ///
    /// - Returns: The button styled as a full-width primary pill.
    public func primaryPill() -> some View {
        controlSize(.large)
            .buttonSizing(.flexible)
            .buttonBorderShape(.capsule)
            .font(.body)
    }

    /// Makes a bordered button span the available width as a pill.
    ///
    /// - Returns: The button styled as a full-width secondary pill.
    public func secondaryPill() -> some View {
        buttonStyle(.bordered)
            .controlSize(.large)
            .buttonSizing(.flexible)
            .buttonBorderShape(.capsule)
            .font(.body)
    }
}

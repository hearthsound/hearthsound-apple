// SPDX-License-Identifier: MPL-2.0
// BusyButton: a design-system button whose label shows a spinner while its action runs.
import SwiftUI

/// A button whose text is replaced by a spinner while its action runs.
///
/// Use this for every button that can become busy. The caller passes the title,
/// an optional symbol, the style and color, and whether the action is running;
/// layout modifiers such as ``primaryPill()``, ``secondaryPill()``, `.disabled`
/// and `.labelStyle` apply to the button as usual. A busy button keeps its full
/// color, also when the caller disables it, and ignores taps.
public struct BusyButton: View {
    /// How the button is drawn.
    public enum Style: Sendable {
        /// Filled with the app's accent color, for the main action of a screen.
        case accent
        /// Bordered, using the given color or the primary label color.
        case bordered
        /// A plain label button, for use inside a menu or list row.
        case plain
    }

    private let title: Text
    private let systemImage: String?
    private let isBusy: Bool
    private let style: Style
    private let color: Color?
    private let role: ButtonRole?
    private let accessibilityTitle: Text?
    private let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    /// Creates a busy button.
    ///
    /// - Parameters:
    ///   - title: The button label.
    ///   - systemImage: The SF Symbol before the label, when any.
    ///   - isBusy: Whether a progress spinner replaces the label.
    ///   - style: How the button is drawn.
    ///   - color: The label and spinner color of a bordered or plain button. An
    ///     accent button always uses the accent contrast color.
    ///   - role: The button's semantic role, such as destructive.
    ///   - accessibilityTitle: The name VoiceOver reads, when it differs from the label.
    ///   - action: The action run when the button is tapped.
    public init(
        _ title: Text,
        systemImage: String? = nil,
        isBusy: Bool = false,
        style: Style = .accent,
        color: Color? = nil,
        role: ButtonRole? = nil,
        accessibilityTitle: Text? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.isBusy = isBusy
        self.style = style
        self.color = color
        self.role = role
        self.accessibilityTitle = accessibilityTitle
        self.action = action
    }

    /// The button with its style, label and busy state.
    public var body: some View {
        styledButton
            .environment(\.isEnabled, looksEnabled)
            .allowsHitTesting(!isBusy)
            .accessibilityLabel(accessibilityTitle ?? title)
            .accessibilityValue(isBusy ? Text("In progress", bundle: #bundle) : Text(verbatim: ""))
    }

    /// The button in its style.
    @ViewBuilder
    private var styledButton: some View {
        let button = Button(role: role) {
            guard !isBusy else { return }
            action()
        } label: {
            styledLabel
        }
        switch style {
        case .accent:
            button
                .buttonStyle(.borderedProminent)
                .tint(Color.hsRunning)
        case .bordered:
            button
                .buttonStyle(.bordered)
                .tint(color ?? Color.primary)
        case .plain:
            button
        }
    }

    /// Whether the button is drawn in full color: while it can be tapped, and while its action runs.
    private var looksEnabled: Bool {
        isEnabled || isBusy
    }

    /// The label and spinner, colored for the style, color and enabled state.
    @ViewBuilder
    private var styledLabel: some View {
        switch style {
        case .accent:
            busyLabel
                .foregroundStyle(looksEnabled ? Color.hsOnAccent : Color.secondary)
                .tint(looksEnabled ? Color.hsOnAccent : Color.secondary)
        case .bordered:
            if color == nil {
                busyLabel
                    .foregroundStyle(looksEnabled ? Color.primary : Color.secondary)
                    .tint(looksEnabled ? Color.primary : Color.secondary)
            } else {
                busyLabel
            }
        case .plain:
            if let color {
                busyLabel
                    .foregroundStyle(color)
                    .tint(color)
            } else {
                busyLabel
            }
        }
    }

    /// The label and the spinner that replaces it while busy.
    private var busyLabel: some View {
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
    }
}

/// A label that fades out and shows a progress spinner in its place
/// while busy, keeping the same size.
private struct BusyLabel<Content: View>: View {
    private let isBusy: Bool
    private let content: Content

    /// Creates a busy label.
    ///
    /// - Parameters:
    ///   - isBusy: Whether the spinner shows in place of the content.
    ///   - content: The content shown while not busy.
    init(isBusy: Bool, @ViewBuilder content: () -> Content) {
        self.isBusy = isBusy
        self.content = content()
    }

    /// The content, or a spinner over the same space, crossfading when busy changes.
    var body: some View {
        content
            .opacity(isBusy ? 0 : 1)
            .overlay {
                if isBusy {
                    ProgressView()
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isBusy)
    }
}

extension View {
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

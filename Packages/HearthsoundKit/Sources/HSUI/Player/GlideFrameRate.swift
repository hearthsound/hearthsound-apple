// SPDX-License-Identifier: MPL-2.0
// GlideFrameRate: asks the display for its highest frame rate while the lyrics glide.
#if os(iOS)
import SwiftUI
import UIKit

/// An invisible view that asks for up to 120 frames per second for the length of a glide.
///
/// SwiftUI chooses the rate of an animation by its speed, so a glide would drop to 60 frames per second as it slows
/// down. Between glides nothing is asked for, which saves power. The system decides the actual rate.
struct GlideFrameRate: UIViewRepresentable {
    /// The number of glides so far; a new number starts the request.
    let glides: Int

    /// Creates the view that holds the request.
    func makeUIView(context: Context) -> GlideFrameRateView {
        GlideFrameRateView(glides: glides)
    }

    /// Starts the request when another glide began.
    func updateUIView(_ view: GlideFrameRateView, context: Context) {
        view.update(glides: glides)
    }

    /// Ends the request with the view.
    static func dismantleUIView(_ view: GlideFrameRateView, coordinator: ()) {
        view.stop()
    }
}

/// The view whose update link carries the request.
final class GlideFrameRateView: UIView {
    /// How long a glide needs to come to rest; its spring runs on after its nominal duration.
    private static let settleTime: Duration = .milliseconds(900)

    private var glides: Int
    private var endTask: Task<Void, Never>?
    private lazy var link: UIUpdateLink = {
        // Without an action, asking for continuous updates traps.
        let link = UIUpdateLink(view: self) { _, _ in }
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.requiresContinuousUpdates = true
        return link
    }()

    /// Creates the view without a request.
    ///
    /// - Parameter glides: The number of glides so far.
    init(glides: Int) {
        self.glides = glides
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Requests the high frame rate when another glide began, until it has come to rest.
    ///
    /// - Parameter glides: The number of glides so far.
    func update(glides: Int) {
        guard glides != self.glides else { return }
        self.glides = glides
        endTask?.cancel()
        link.isEnabled = true
        endTask = Task { [weak self] in
            try? await Task.sleep(for: Self.settleTime)
            guard !Task.isCancelled else { return }
            self?.link.isEnabled = false
        }
    }

    /// Ends the request at once.
    func stop() {
        endTask?.cancel()
        link.isEnabled = false
    }
}
#endif

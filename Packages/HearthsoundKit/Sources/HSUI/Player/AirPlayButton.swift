// SPDX-License-Identifier: MPL-2.0
// AirPlayButton: the system route picker for choosing an AirPlay output on iOS.
import Foundation
import SwiftUI
#if os(iOS)
import AVKit

/// The system AirPlay route picker, laid out like the player's own controls.
struct AirPlayButton: UIViewRepresentable {
    /// Creates the route picker.
    ///
    /// - Parameter context: The representable context.
    /// - Returns: The picker view.
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.backgroundColor = .clear
        picker.tintColor = .label
        picker.accessibilityLabel = String(localized: "AirPlay", bundle: #bundle)
        return picker
    }

    /// Leaves the picker as the system manages it.
    ///
    /// - Parameters:
    ///   - uiView: The route picker.
    ///   - context: The representable context.
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
#endif

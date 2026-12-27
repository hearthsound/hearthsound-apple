// SPDX-License-Identifier: MPL-2.0
// CarPlayController: owns the CarPlay interface: its root tabs and the screens above them.
#if os(iOS)
import CarPlay
import HSScreens
import UIKit

/// Owns the CarPlay interface for one connected car.
///
/// It lives in this module because every visible CarPlay string comes from the
/// module's string catalog.
@MainActor
public final class CarPlayController {
    private let model: AppModel
    private let interface: CPInterfaceController
    private var isStarted = false

    /// Creates the CarPlay controller.
    ///
    /// - Parameters:
    ///   - model: The app model.
    ///   - interface: The interface controller handed to the scene delegate.
    public init(model: AppModel, interface: CPInterfaceController) {
        self.model = model
        self.interface = interface
    }

    /// Sets the root tabs. Call inside the scene delegate's connect callback.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        let home = makeListTemplate(title: "Home", symbol: "house.fill")
        let library = makeListTemplate(title: "Library", symbol: "square.stack.fill")
        interface.setRootTemplate(
            CPTabBarTemplate(templates: [home, library]),
            animated: true,
            completion: nil
        )
    }

    /// Releases what the controller holds. The car already cleared the interface.
    public func stop() {
        isStarted = false
    }

    /// Creates an empty list tab with its symbol.
    ///
    /// - Parameters:
    ///   - title: The localized tab title.
    ///   - symbol: The SF Symbol name of the tab image.
    /// - Returns: A list template suitable for a root tab.
    private func makeListTemplate(title: LocalizedStringResource, symbol: String) -> CPListTemplate {
        let template = CPListTemplate(
            title: String(localized: title),
            sections: []
        )
        template.tabImage = UIImage(systemName: symbol)
        return template
    }
}
#endif

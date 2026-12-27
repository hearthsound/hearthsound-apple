// SPDX-License-Identifier: MPL-2.0
// CarPlaySceneDelegate: connects and disconnects the CarPlay scene.
import CarPlay
import Foundation
import HSScreens
import HSUI
import UIKit

/// The CarPlay scene delegate.
///
/// The car can launch the app without the phone's window, so the delegate
/// starts the app model itself. While connected it owns the CarPlay controller.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var controller: CarPlayController?

    /// The car connected: starts the app model and shows the root tabs.
    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        let model = AppRuntime.shared.model
        model.start()
        model.carConnected()
        let controller = CarPlayController(model: model, interface: interfaceController)
        self.controller = controller
        controller.start()
    }

    /// The car disconnected: stops and releases the controller.
    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        controller?.stop()
        controller = nil
        AppRuntime.shared.model.carDisconnected()
    }
}

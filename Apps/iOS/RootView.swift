// SPDX-License-Identifier: MPL-2.0
// RootView: the app's root view, showing the app UI and forwarding scene phase changes.
import HSScreens
import HSUI
import SwiftUI

/// The app's root view.
struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase

    /// The app UI, with lifecycle forwarding to the app model.
    var body: some View {
        AppView(model: AppRuntime.shared.model)
            .onAppear {
                AppRuntime.shared.model.start()
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active:
                    AppRuntime.shared.model.sceneBecameActive()
                case .background:
                    AppRuntime.shared.model.sceneEnteredBackground()
                default:
                    break
                }
            }
    }
}

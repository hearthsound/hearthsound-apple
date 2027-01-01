// SPDX-License-Identifier: MPL-2.0
// HearthsoundApp: the iOS app entry point.
import SwiftUI

/// The Hearthsound iOS application.
@main
struct HearthsoundApp: App {
    /// The single window that shows the app's root view.
    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .backgroundTask(.urlSession(matching: { identifier in
            identifier.hasPrefix("app.hearthsound.downloads.")
        })) { _ in
            await AppRuntime.shared.model.finishTransfers()
        }
    }
}

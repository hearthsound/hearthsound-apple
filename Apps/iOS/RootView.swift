// SPDX-License-Identifier: MPL-2.0
// RootView: the app's initial screen, showing the app version.
import SwiftUI

/// The root screen: a navigation stack with the app version.
struct RootView: View {
    /// The app version and build number read from the main bundle.
    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "-"
        let build = info?["CFBundleVersion"] as? String ?? "-"
        return "\(short) (\(build))"
    }

    /// The screen content.
    var body: some View {
        NavigationStack {
            List {
                LabeledContent("Version", value: version)
            }
            .navigationTitle("Hearthsound")
        }
    }
}

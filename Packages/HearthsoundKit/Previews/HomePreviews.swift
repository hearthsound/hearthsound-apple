// SPDX-License-Identifier: MPL-2.0
// HomePreviews: the Home tab in each of its states.
import SwiftUI
@testable import HSUI

#Preview("Loading") {
    PreviewSession(server: .silent) { HomeScreen(session: $0) }
}

#Preview("Filled") {
    PreviewSession(server: .silent, fill: Samples.filledHome) { HomeScreen(session: $0) }
}

#Preview("Empty") {
    PreviewSession(server: .silent, fill: Samples.emptyHome) { HomeScreen(session: $0) }
}

#Preview("Failed") {
    PreviewSession(server: .unreachable, starts: true) { HomeScreen(session: $0) }
}

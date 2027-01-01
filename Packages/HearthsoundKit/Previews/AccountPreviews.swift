// SPDX-License-Identifier: MPL-2.0
// AccountPreviews: the account sheet with its storage setting, and while signing out.
import Foundation
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// The states of the account sheet.
enum AccountScene: String, PreviewScene {
    /// The account with its storage setting.
    case signedIn = "Signed In"
    /// Signing out is in progress, with the spinner in the button.
    case signingOut = "Signing Out"

    /// Starts signing out once the session exists.
    @MainActor
    func prepare(_ session: SessionModel) async {
        guard self == .signingOut else { return }
        Task { await session.signOut() }
        await SamplePlayback.waitUntil { session.isSigningOut }
    }
}

#Preview("Settings", arguments: AccountScene.allCases) { scene in
    PreviewSession(chrome: .none, server: .silent, prepare: { session, _ in
        await scene.prepare(session)
    }) { session in
        AccountView(session: session)
    }
}

#Preview("Storage") {
    PreviewSession(server: .sample, starts: false, fill: { library in
        try? await library.saveDownloadSource(key: "liked", songs: [Samples.song(id: "tr_1")])
    }) { session in
        NavigationStack {
            StorageView(session: session)
        }
    }
}

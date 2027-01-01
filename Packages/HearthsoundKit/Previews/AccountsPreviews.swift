// SPDX-License-Identifier: MPL-2.0
// AccountsPreviews: the saved accounts list in each of its states.
import Foundation
import HSModel
import HSScreens
import SwiftUI
@testable import HSUI

/// Sample saved accounts for the previews of the accounts screens.
enum SampleAccounts {
    /// The first saved account.
    static let first = Account(
        id: "account-1",
        address: URL(string: "http://192.168.1.5:4399")!,
        userID: "us_1",
        username: "sam",
        displayName: "Sam",
        keyID: "ak_1",
        isAdmin: true,
        canAcquire: true,
        canDownload: true,
        serverVersion: .minimum
    )

    /// The second saved account, on another server.
    static let second = Account(
        id: "account-2",
        address: URL(string: "https://music.example.com")!,
        userID: "us_2",
        username: "alex",
        displayName: "Alex Rivera",
        keyID: "ak_2",
        isAdmin: false,
        canAcquire: true,
        canDownload: true,
        serverVersion: .minimum
    )

    /// An account with a very long name and address.
    static let long = Account(
        id: "account-3",
        address: URL(string: "https://home.example.net:8443")!,
        userID: "us_3",
        username: "maximiliana.constantinopolous",
        displayName: "Maximiliana Constantinopolous-Wolfeschlegelsteinhausen",
        keyID: "ak_3",
        isAdmin: false,
        canAcquire: true,
        canDownload: true,
        serverVersion: .minimum
    )
}

/// The states of the accounts list.
enum AccountsScene: String, PreviewScene {
    /// Only the active account.
    case one = "One"
    /// Two accounts, the first active.
    case several = "Several"
    /// Long names, with the servers still readable.
    case longNames = "Long Names"
    /// The switch failed and the message is below the list.
    case keyUnreadable = "Key Unreadable"

    /// The accounts to list.
    var accounts: [Account] {
        switch self {
        case .one:
            return [SampleAccounts.first]
        case .several, .keyUnreadable:
            return [SampleAccounts.first, SampleAccounts.second]
        case .longNames:
            return [SampleAccounts.long, SampleAccounts.second, SampleAccounts.first]
        }
    }

    /// Whether the failure text is shown.
    var showsFailure: Bool {
        self == .keyUnreadable
    }
}

#Preview("Accounts", arguments: AccountsScene.allCases) { scene in
    NavigationStack {
        AccountsView(
            accounts: scene.accounts,
            activeID: SampleAccounts.first.id,
            showsFailure: scene.showsFailure,
            onSwitch: { _ in },
            onAdd: {}
        )
    }
    .appStyle()
}

/// The Accounts page inside Settings, with an app model listing two saved accounts behind it.
private struct AccountsScreenPreview: View {
    @State private var session: SessionModel?
    @State private var app: AppModel?

    /// The screen, once the session and the app model exist.
    var body: some View {
        Group {
            if let session, let app {
                NavigationStack {
                    AccountsScreen(session: session)
                }
                .environment(app)
            } else {
                Color.clear
            }
        }
        .appStyle()
        .task {
            guard session == nil else { return }
            let world = PreviewWorld(server: .silent)
            let (made, _) = world.session()
            let active = Account(
                id: "preview",
                address: made.account.address,
                userID: "us_1",
                username: "sam",
                displayName: "Sam",
                keyID: nil,
                isAdmin: true,
                canAcquire: true,
                canDownload: true,
                serverVersion: .minimum
            )
            _ = try? await world.accountStore.save(active)
            _ = try? await world.accountStore.save(SampleAccounts.second, makeActive: false)
            let model = AppModel(dependencies: world.dependencies())
            model.start()
            await SamplePlayback.waitUntil { model.accounts.count == 2 }
            session = made
            app = model
        }
    }
}

#Preview("Accounts Screen") {
    AccountsScreenPreview()
}

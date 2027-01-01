// SPDX-License-Identifier: MPL-2.0
// AccountsView: the saved accounts list, switching and adding another account.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The saved accounts with the active one checked, Add Account and the failure text.
///
/// Takes plain values so every state can be previewed and tested without a session.
struct AccountsView: View {
    /// The saved accounts to list.
    let accounts: [Account]
    /// The id of the active account.
    let activeID: String?
    /// Whether reading the saved account failed.
    let showsFailure: Bool
    /// Called when a row is tapped.
    let onSwitch: (Account) -> Void
    /// Called when Add Account is tapped.
    let onAdd: () -> Void

    /// The list.
    var body: some View {
        List {
            Section {
                ForEach(accounts) { account in
                    Button {
                        onSwitch(account)
                    } label: {
                        AccountRow(account: account, isActive: account.id == activeID)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("accounts.row.\(account.id)")
                }
            } footer: {
                Text(
                    "Switching stops the music. Downloads of the other account wait until you switch back.",
                    bundle: #bundle
                )
            }
            Section {
                Button {
                    onAdd()
                } label: {
                    Text("Add Account", bundle: #bundle)
                }
                .accessibilityIdentifier("accounts.add")
            }
            if showsFailure {
                Section {
                    Text("Could not read the saved account.", bundle: #bundle)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("accounts.failure")
                }
            }
        }
        .navigationTitle(Text("Accounts", bundle: #bundle))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One saved account row: the display name, the username and server below it, and a check mark when active.
struct AccountRow: View {
    /// The account to show.
    let account: Account
    /// Whether this account is the active one.
    let isActive: Bool

    /// The row.
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(account.displayName)
                Text(verbatim: summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if isActive {
                Image(systemName: "checkmark")
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    /// The username followed by the server's host and port.
    private var summary: String {
        let host = account.address.host ?? ""
        let server = account.address.port.map { "\(host):\($0)" } ?? host
        return "\(account.username), \(server)"
    }
}

/// One Add Account sheet: the connect model and the id that presents it.
private struct AddAccountSheet: Identifiable {
    /// The sheet's identity.
    let id = UUID()
    /// The connect model of the sheet.
    let model: ConnectModel
}

/// The Accounts page of Settings: the saved accounts, switching and the Add Account sheet.
struct AccountsScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @Environment(AppModel.self) private var app: AppModel?
    @Environment(\.dismiss) private var dismiss
    @State private var showsFailure = false
    @State private var switching = false
    @State private var add: AddAccountSheet?

    /// The saved accounts, with the open session's copy of the active account in place of the stored one.
    private var accounts: [Account] {
        guard let app else { return [session.account] }
        return app.accounts.map { $0.id == session.account.id ? session.account : $0 }
    }

    /// The page.
    var body: some View {
        AccountsView(
            accounts: accounts,
            activeID: session.account.id,
            showsFailure: showsFailure,
            onSwitch: { account in
                Task { await switchTo(account) }
            },
            onAdd: { presentAdd() }
        )
        .sheet(item: $add) { sheet in
            ConnectView(model: sheet.model, onCancel: { add = nil })
                .onDisappear { sheet.model.stop() }
        }
    }

    /// Switches to another saved account: closes Settings when the switch started, or shows the failure.
    ///
    /// Tapping the account that is already open does nothing.
    ///
    /// - Parameter account: The account whose row was tapped.
    private func switchTo(_ account: Account) async {
        guard !switching, let app, account.id != session.account.id else { return }
        switching = true
        showsFailure = false
        let started = await app.switchAccount(to: account.id)
        switching = false
        if started {
            dismiss()
        } else if !app.isSwitchingAccount {
            showsFailure = true
        }
    }

    /// Presents the Add Account sheet with its own connect model, which lists no saved accounts.
    private func presentAdd() {
        guard let app else { return }
        add = AddAccountSheet(model: app.makeAddAccountModel())
    }
}

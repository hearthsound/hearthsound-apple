// SPDX-License-Identifier: MPL-2.0
// AccountView: account details and sign out confirmation.
import Foundation
import HSScreens
import SwiftUI

/// The account sheet showing the user, server, version and Sign Out.
struct AccountView: View {
    /// The signed-in session.
    let session: SessionModel

    @Environment(\.dismiss) private var dismiss
    @State private var confirmingSignOut = false

    /// The account form with a destructive Sign Out button.
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent {
                        Text(session.account.displayName)
                    } label: {
                        Text("User", bundle: #bundle)
                    }
                    LabeledContent {
                        Text(session.account.address.absoluteString)
                    } label: {
                        Text("Server", bundle: #bundle)
                    }
                    LabeledContent {
                        Text(session.account.serverVersion.description)
                    } label: {
                        Text("Server Version", bundle: #bundle)
                    }
                    LabeledContent {
                        Text(appVersion)
                    } label: {
                        Text("App Version", bundle: #bundle)
                    }
                }
                Section {
                    Button(role: .destructive) {
                        confirmingSignOut = true
                    } label: {
                        HStack(spacing: 8) {
                            Text("Sign Out", bundle: #bundle)
                            if session.isSigningOut {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(session.isSigningOut)
                    .accessibilityIdentifier("account.signOut")
                }
            }
            .navigationTitle(Text("Account", bundle: #bundle))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Done", bundle: #bundle)
                    }
                }
            }
            .confirmationDialog(
                Text("Sign Out?", bundle: #bundle),
                isPresented: $confirmingSignOut,
                titleVisibility: .visible
            ) {
                Button(role: .destructive) {
                    Task {
                        await session.signOut()
                        dismiss()
                    }
                } label: {
                    Text("Sign Out", bundle: #bundle)
                }
                .accessibilityIdentifier("account.confirmSignOut")
                Button(role: .cancel) {
                } label: {
                    Text("Cancel", bundle: #bundle)
                }
            } message: {
                Text("You will need to sign in again to play music.", bundle: #bundle)
            }
        }
    }

    /// The app's short version string from its bundle.
    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
    }
}

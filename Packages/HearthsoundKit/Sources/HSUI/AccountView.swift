// SPDX-License-Identifier: MPL-2.0
// AccountView: account details and sign out confirmation.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// The account sheet showing the user, server, version and Sign Out.
struct AccountView: View {
    /// The signed-in session.
    let session: SessionModel

    @Environment(\.dismiss) private var dismiss
    @State private var confirmingSignOut = false
    @State private var unsentCount = 0
    @State private var preparingSignOut = false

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
                    NavigationLink {
                        AddressesView(session: session)
                    } label: {
                        LabeledContent {
                            Text(verbatim: session.account.address.absoluteString)
                        } label: {
                            Text("Server", bundle: #bundle)
                        }
                    }
                    .accessibilityIdentifier("account.addresses")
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
                    NavigationLink {
                        AccountsScreen(session: session)
                    } label: {
                        Text("Accounts", bundle: #bundle)
                    }
                    .accessibilityIdentifier("account.accounts")
                    .disabled(session.isSigningOut)
                    NavigationLink {
                        PasswordView(session: session)
                    } label: {
                        Text("Password", bundle: #bundle)
                    }
                    .accessibilityIdentifier("account.password")
                    .disabled(session.isSigningOut)
                    NavigationLink {
                        CredentialsScreen(kind: .apiKey, session: session)
                    } label: {
                        Text("API Keys", bundle: #bundle)
                    }
                    .accessibilityIdentifier("account.apiKeys")
                    .disabled(session.isSigningOut)
                    NavigationLink {
                        CredentialsScreen(kind: .appPassword, session: session)
                    } label: {
                        Text("App Passwords", bundle: #bundle)
                    }
                    .accessibilityIdentifier("account.appPasswords")
                    .disabled(session.isSigningOut)
                    NavigationLink {
                        ServicesScreen(session: session)
                    } label: {
                        Text("Connected Services", bundle: #bundle)
                    }
                    .accessibilityIdentifier("account.services")
                    .disabled(session.isSigningOut)
                }
                Section {
                    NavigationLink {
                        CustomizeHomeView(model: session.home)
                    } label: {
                        Text("Customize Home", bundle: #bundle)
                    }
                    .accessibilityIdentifier("account.customizeHome")
                }
                Section {
                    NavigationLink {
                        StorageView(session: session)
                    } label: {
                        LabeledContent {
                            Text(verbatim: storageSummary)
                        } label: {
                            Text("Storage", bundle: #bundle)
                        }
                    }
                    .accessibilityIdentifier("account.storage")
                }
                Section {
                    Toggle(isOn: Binding(
                        get: { session.playback.isAutoplayOn },
                        set: { session.radioPreferences.setAutoplay($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Autoplay", bundle: #bundle)
                            Text("When the queue ends, keep playing songs like the ones you played.", bundle: #bundle)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("account.autoplay")
                    if session.radioPreferences.autoplayFailed {
                        Text("Could not save this setting.", bundle: #bundle)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("account.autoplay.failure")
                    }
                    Picker(selection: Binding(
                        get: { session.radioPreferences.artistSpacing },
                        set: { session.radioPreferences.setArtistSpacing($0) }
                    )) {
                        ForEach(
                            RadioPreferences.minimumSpacing...RadioPreferences.maximumSpacing,
                            id: \.self
                        ) { count in
                            Text("\(count) songs", bundle: #bundle).tag(count)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Artist Spacing", bundle: #bundle)
                            Text("How many songs play on a station before the same artist comes back.", bundle: #bundle)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("account.artistSpacing")
                    if session.radioPreferences.spacingFailed {
                        Text("Could not save this setting.", bundle: #bundle)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("account.artistSpacing.failure")
                    }
                } header: {
                    Text("Radio", bundle: #bundle)
                }
            }
            .formActions {
                Button(role: .destructive) {
                    preparingSignOut = true
                    Task {
                        await session.prepareSignOut()
                        unsentCount = session.unsentCount()
                        preparingSignOut = false
                        confirmingSignOut = true
                    }
                } label: {
                    BusyLabel(isBusy: session.isSigningOut || preparingSignOut) {
                        Text("Sign Out", bundle: #bundle)
                    }
                }
                .secondaryPill()
                .tint(.red)
                .disabled(session.isSigningOut || preparingSignOut)
                .accessibilityLabel(Text("Sign Out", bundle: #bundle))
                .accessibilityValue(
                    session.isSigningOut || preparingSignOut
                        ? Text("In progress", bundle: #bundle)
                        : Text(verbatim: "")
                )
                .accessibilityIdentifier("account.signOut")
            }
            .navigationTitle(Text("Settings", bundle: #bundle))
            .task {
                await session.refreshDownloadUsage()
                await session.refreshSongCacheUsage()
            }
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
                Text(verbatim: signOutMessage)
            }
        }
    }

    /// The downloads and played songs sizes shown at the end of the Storage row.
    private var storageSummary: String {
        String(
            format: String(localized: "Downloads %@, Played %@", bundle: #bundle),
            StorageView.sizeText(session.downloadBytes ?? 0),
            session.songCacheUsed.map { StorageView.sizeText($0) } ?? "-"
        )
    }

    /// The sign-out confirmation message, naming the downloads that are deleted with the account.
    private var signOutMessage: String {
        let base = String(localized: "You will need to sign in again to play music.", bundle: #bundle)
        var text = base
        let used = session.downloadBytes ?? 0
        if used > 0 {
            let extra = String(
                format: String(localized: "This also deletes %@ of downloads.", bundle: #bundle),
                StorageView.sizeText(used)
            )
            text += " \(extra)"
        }
        if session.connectionStatus != .online, unsentCount > 0 {
            let warning = String(
                format: String(
                    localized: "%lld likes, ratings or plays have not reached the server and will be lost.",
                    bundle: #bundle
                ),
                Int64(unsentCount)
            )
            text += " \(warning)"
        }
        return text
    }

    /// The app's short version string from its bundle.
    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
    }
}

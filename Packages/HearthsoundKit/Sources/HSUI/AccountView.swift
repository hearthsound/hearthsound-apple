// SPDX-License-Identifier: MPL-2.0
// AccountView: account details and sign out confirmation.
import Foundation
import HSModel
import HSScreens
import HSStore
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
                    NavigationLink {
                        CustomizeHomeView(model: session.home)
                    } label: {
                        Text("Customize Home", bundle: #bundle)
                    }
                    .accessibilityIdentifier("account.customizeHome")
                }
                Section {
                    Picker(
                        selection: Binding(
                            get: { session.songCacheLimit },
                            set: { limit in
                                Task { await session.setSongCacheLimit(limit) }
                            }
                        )
                    ) {
                        ForEach(SongCache.limits, id: \.self) { limit in
                            Text(Self.limitLabel(limit), bundle: #bundle).tag(limit)
                        }
                    } label: {
                        Text("Keep Played Songs", bundle: #bundle)
                    }
                    .accessibilityIdentifier("account.songCacheLimit")
                    LabeledContent {
                        if let used = session.songCacheUsed {
                            Text(verbatim: used.formatted(.byteCount(style: .file)))
                        } else {
                            Text(verbatim: "0 MB").redacted(reason: .placeholder)
                        }
                    } label: {
                        Text("Used", bundle: #bundle)
                    }
                    .accessibilityIdentifier("account.songCacheUsed")
                } header: {
                    Text("Storage", bundle: #bundle)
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
                    confirmingSignOut = true
                } label: {
                    HStack(spacing: 8) {
                        Text("Sign Out", bundle: #bundle)
                        if session.isSigningOut {
                            ProgressView()
                        }
                    }
                }
                .secondaryPill()
                .tint(.red)
                .disabled(session.isSigningOut)
                .accessibilityIdentifier("account.signOut")
            }
            .navigationTitle(Text("Settings", bundle: #bundle))
            .task {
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
                Text("You will need to sign in again to play music.", bundle: #bundle)
            }
        }
    }

    /// The name of one storage limit.
    ///
    /// - Parameter limit: The limit in bytes; zero is Off.
    /// - Returns: The localized name.
    private static func limitLabel(_ limit: Int64) -> LocalizedStringKey {
        switch limit {
        case 0: "Off"
        case 500_000_000: "500 MB"
        case 1_000_000_000: "1 GB"
        case 2_000_000_000: "2 GB"
        case 5_000_000_000: "5 GB"
        case 10_000_000_000: "10 GB"
        case 20_000_000_000: "20 GB"
        default: "Off"
        }
    }

    /// The app's short version string from its bundle.
    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
    }
}

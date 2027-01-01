// SPDX-License-Identifier: MPL-2.0
// ServicesView: the Connected Services page, one row per service the server offers.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The Connected Services page: one row per service, with its layers and whether the account linked it.
///
/// Takes plain values so every state can be previewed and tested without a session.
struct ServicesView<Destination: View>: View {
    /// The list's phase.
    let phase: ServicesModel.Phase
    /// The services to list.
    let services: [ConnectedService]
    /// Why the last reload failed, shown below the list.
    let loadFailure: HSError?
    /// Reloads the list.
    let onRefresh: () async -> Void
    /// The page of one service.
    let destination: (ConnectedService) -> Destination

    /// The page.
    var body: some View {
        List {
            content
            if let loadFailure, phase == .loaded {
                Section {
                    Text(accountFailureText(loadFailure))
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("services.failure")
                }
            }
        }
        .refreshable {
            await onRefresh()
        }
        .navigationTitle(Text("Connected Services", bundle: #bundle))
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The list's content for its phase: a spinner, the failure with Try Again, or the rows.
    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            Section {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("services.loading")
            }
        case .failed(let error):
            Section {
                Text(accountFailureText(error))
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("services.failure")
                Button {
                    Task { await onRefresh() }
                } label: {
                    Text("Try Again", bundle: #bundle)
                }
                .accessibilityIdentifier("services.retry")
            }
        case .loaded:
            if services.isEmpty {
                Section {
                    Text("No Services to Connect", bundle: #bundle)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("services.empty")
                    Text("Services your server offers show up here.", bundle: #bundle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(services) { service in
                        NavigationLink {
                            destination(service)
                        } label: {
                            ServiceRow(service: service)
                        }
                        .accessibilityIdentifier("services.row.\(service.slug)")
                    }
                }
            }
        }
    }
}

/// One service row: its name, what it takes part in, and whether the account linked it.
struct ServiceRow: View {
    /// The service to show.
    let service: ConnectedService

    /// The row.
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(service.name)
                if !layerText.isEmpty {
                    Text(verbatim: layerText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: linkText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if service.lastError != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel(Text("Delivery Error", bundle: #bundle))
                    .accessibilityIdentifier("services.errorMark")
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// The layers the service takes part in, in words; unknown layers are left out.
    private var layerText: String {
        var parts: [String] = []
        if service.isScrobbler {
            parts.append(String(localized: "Scrobbling", bundle: #bundle))
        }
        if service.isDiscovery {
            parts.append(String(localized: "Recommendations", bundle: #bundle))
        }
        return parts.joined(separator: ", ")
    }

    /// Whether the account linked the service, and as whom.
    private var linkText: String {
        guard service.isLinked else {
            return String(localized: "Not Connected", bundle: #bundle)
        }
        if let account = service.accountName, !account.isEmpty {
            return String(format: String(localized: "Connected as %@", bundle: #bundle), account)
        }
        return String(localized: "Connected", bundle: #bundle)
    }
}

/// The Connected Services page of Settings, reading the session's model.
struct ServicesScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @Environment(\.scenePhase) private var scenePhase

    /// The page.
    var body: some View {
        ServicesView(
            phase: session.services.phase,
            services: session.services.services,
            loadFailure: session.services.loadFailure,
            onRefresh: {
                await session.services.load()
            },
            destination: { service in
                ServiceScreen(slug: service.slug, session: session)
            }
        )
        .task {
            await session.services.load()
        }
        .onChange(of: scenePhase) { _, new in
            guard new == .active else { return }
            Task { await session.services.load() }
        }
    }
}

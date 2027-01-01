// SPDX-License-Identifier: MPL-2.0
// FetchesScreen: the songs and albums the server is fetching, each with its state and a Cancel button.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// The list of the songs and albums the server is fetching.
struct FetchesScreen: View {
    /// The signed-in session.
    let session: SessionModel

    /// The screen body.
    var body: some View {
        let fetches = session.fetches
        Group {
            if fetches.rows.isEmpty {
                if let error = fetches.error {
                    failureView(error)
                } else if fetches.hasLoaded {
                    emptyView
                } else {
                    loadingView
                }
            } else {
                content(fetches)
            }
        }
        .navigationTitle(Text("Fetches", bundle: #bundle))
        .navigationBarTitleDisplayMode(.large)
        .sessionChrome(session)
        .connectionStatus(session)
        .task {
            await fetches.screenAppeared()
        }
    }

    /// The rows with paging and the status of a failed read.
    ///
    /// - Parameter fetches: The fetches model.
    private func content(_ fetches: FetchesModel) -> some View {
        let online = session.connectionStatus == .online || session.connectionStatus == .checking
        let canCancel = online && fetches.error == nil && fetches.pageError == nil
        return List {
            Section {
                ForEach(fetches.rows) { row in
                    FetchRow(
                        row: row,
                        lookup: fetches.lookup(for: row.acquisition.targetID),
                        loader: session.artwork,
                        canCancel: canCancel,
                        onCancel: {
                            Task { await fetches.cancel(row.id) }
                        }
                    )
                    .onAppear {
                        fetches.rowAppeared(row.id)
                    }
                    .onDisappear {
                        fetches.rowDisappeared(row.id)
                    }
                    .task {
                        if row.id == fetches.rows.last?.id {
                            await fetches.loadNextPage()
                        }
                    }
                }
            }
            .listSectionSeparator(.hidden)
            footer(fetches)
        }
        .listStyle(.plain)
        .pageBottomSpace(endsWithListRow: true)
        .refreshable {
            await session.reconnectIfNeeded()
            await fetches.refresh()
        }
    }

    /// The last row of the list: a spinner for the next page, Try Again for a failed page, or the failure of a
    /// refresh while rows are shown.
    ///
    /// - Parameter fetches: The fetches model.
    @ViewBuilder
    private func footer(_ fetches: FetchesModel) -> some View {
        if fetches.isLoadingPage {
            ProgressView()
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
        } else if let error = fetches.pageError {
            VStack(spacing: 8) {
                Text(StatusMessage(error: error).text)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    Task { await fetches.retryNextPage() }
                } label: {
                    Text("Try Again", bundle: #bundle)
                }
            }
            .frame(maxWidth: .infinity)
            .listRowSeparator(.hidden)
        } else if let error = fetches.error {
            Text(StatusMessage(error: error).text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowSeparator(.hidden)
        }
    }

    /// Three placeholder rows while the first page loads.
    private var loadingView: some View {
        List {
            Section {
                ForEach(0..<3, id: \.self) { _ in
                    FetchPlaceholderRow()
                }
            }
            .listSectionSeparator(.hidden)
        }
        .listStyle(.plain)
        .pageBottomSpace(endsWithListRow: true)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The view when nothing is being fetched.
    private var emptyView: some View {
        ContentUnavailableView {
            Label {
                Text("Nothing Is Being Fetched", bundle: #bundle)
            } icon: {
                Image(systemName: "arrow.down.circle")
            }
        } description: {
            Text("Songs the server gets for you show up here while they are on their way.", bundle: #bundle)
        }
    }

    /// The view when the first page failed.
    ///
    /// - Parameter error: The failure of the read.
    private func failureView(_ error: HSError) -> some View {
        ContentUnavailableView {
            Label {
                Text("Could Not Load This Page", bundle: #bundle)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
        } description: {
            Text(StatusMessage(error: error).text)
        } actions: {
            Button {
                Task { await session.fetches.refresh() }
            } label: {
                Text("Try Again", bundle: #bundle)
            }
        }
    }
}

/// One fetch row: the cover, the name and artist, the state line and Cancel.
private struct FetchRow: View {
    /// The row shown.
    let row: FetchesModel.Row
    /// What is known about the row's target, or nil while the lookup has not answered.
    let lookup: FetchesModel.Lookup?
    /// The artwork loader.
    let loader: ArtworkLoader
    /// Whether Cancel is offered at all: the server is reachable and the list read cleanly.
    let canCancel: Bool
    /// Cancels the acquisition.
    let onCancel: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// The row content.
    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 12) {
                        artwork
                        details
                    }
                    if showsCancel {
                        cancelButton
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    artwork
                    details
                    Spacer(minLength: 8)
                    if showsCancel {
                        cancelButton
                    }
                }
            }
        }
        .accessibilityIdentifier("fetch.row.\(row.id)")
    }

    /// The title, artist, state and Cancel failure.
    private var details: some View {
        VStack(alignment: .leading, spacing: 2) {
            titleText
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            artistText
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            Text(row.status.text)
                .font(.subheadline)
                .foregroundStyle(statusIsFailure ? Color.hsFailed : Color.secondary)
            if let cancelMessage {
                Text(cancelMessage)
                    .font(.subheadline)
                    .foregroundStyle(Color.hsFailed)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// The Cancel button.
    private var cancelButton: some View {
        Button(action: onCancel) {
            Text("Cancel", bundle: #bundle)
                .font(.subheadline)
                .padding(.vertical, 12)
                .padding(.horizontal, 4)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(verbatim: cancelLabel))
        .accessibilityIdentifier("fetch.cancel.\(row.id)")
    }

    /// Whether the target is an album, from its client id.
    private var isAlbum: Bool {
        row.acquisition.targetID.hasPrefix("al_")
    }

    /// The SF Symbol shown when there is no cover.
    private var symbol: String {
        isAlbum ? "square.stack" : "music.note"
    }

    /// The title, or nil while the lookup has not answered.
    private var title: String? {
        switch lookup {
        case .known(let title, _, _):
            return title
        case .unknown:
            return isAlbum
                ? String(localized: "Unknown Album", bundle: #bundle)
                : String(localized: "Unknown Song", bundle: #bundle)
        case nil:
            return nil
        }
    }

    /// The artist line, or nil while the lookup has not answered or knows none.
    private var artist: String? {
        switch lookup {
        case .known(_, let artist, _):
            return artist.isEmpty ? nil : artist
        case .unknown:
            return nil
        case nil:
            return nil
        }
    }

    /// What VoiceOver says for Cancel: the title it stops when known.
    private var cancelLabel: String {
        guard let title else {
            return String(localized: "Cancel", bundle: #bundle)
        }
        return String(format: String(localized: "Cancel %@", bundle: #bundle), title)
    }

    /// The cover, or a placeholder while the lookup has not answered.
    @ViewBuilder
    private var artwork: some View {
        switch lookup {
        case .known(_, _, let artworkID):
            ArtworkView(id: artworkID, symbol: symbol, loader: loader, pixelSize: 300, side: 44)
        case .unknown:
            ArtworkView(id: nil, symbol: symbol, loader: loader, pixelSize: 300, side: 44)
        case nil:
            RoundedRectangle(cornerRadius: ArtworkView.cornerRadius(side: 44))
                .fill(Color.secondary.opacity(0.2))
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
        }
    }

    /// The title, a placeholder word for an unknown name, or a redacted line while the lookup is pending.
    @ViewBuilder
    private var titleText: some View {
        if let title {
            Text(verbatim: title)
        } else {
            Text(verbatim: "Sample Song")
                .redacted(reason: .placeholder)
                .accessibilityHidden(true)
        }
    }

    /// The artist line, or a redacted line while the lookup is pending.
    @ViewBuilder
    private var artistText: some View {
        if let artist {
            Text(verbatim: artist)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else if lookup == nil {
            Text(verbatim: "Sample Artist")
                .font(.subheadline)
                .redacted(reason: .placeholder)
                .accessibilityHidden(true)
        }
    }

    /// Whether the state line is a failure: a failed fetch, shown in red.
    private var statusIsFailure: Bool {
        row.status != .cancelling && row.acquisition.state == .failed
    }

    /// The message under the state line when Cancel failed or was refused.
    private var cancelMessage: String? {
        switch row.cancel {
        case .couldNotCancel:
            return String(localized: "Could not cancel.", bundle: #bundle)
        case .forbidden:
            return String(localized: "You may not cancel this.", bundle: #bundle)
        case .idle, .cancelling:
            return nil
        }
    }

    /// Whether the Cancel button is shown: a running fetch, Cancel allowed, and nothing in flight or refused.
    private var showsCancel: Bool {
        canCancel && !row.isEnded && row.cancel != .cancelling && row.cancel != .forbidden
    }
}

/// One placeholder row while the first page loads.
private struct FetchPlaceholderRow: View {
    /// The row content.
    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: ArtworkView.cornerRadius(side: 44))
                .fill(Color.secondary.opacity(0.2))
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Sample Song")
                    .redacted(reason: .placeholder)
                    .lineLimit(1)
                Text(verbatim: "Sample Artist")
                    .font(.subheadline)
                    .redacted(reason: .placeholder)
                    .lineLimit(1)
                Text(verbatim: "Downloading 40%")
                    .font(.subheadline)
                    .redacted(reason: .placeholder)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
        }
    }
}

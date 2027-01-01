// SPDX-License-Identifier: MPL-2.0
// DownloadButton: the download, stop, retry and remove button of an album, playlist or Liked Songs page.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// The download button in a page's toolbar for one download source.
///
/// It shows Download when the source is not downloaded, a ring with a stop
/// square while it downloads, a check mark when everything arrived, and an
/// exclamation mark when something failed. Removing asks for confirmation.
struct DownloadButton: View {
    /// The signed-in session.
    let session: SessionModel
    /// The source the page downloads.
    let source: DownloadSource
    /// The songs of the page when known; nil reads the stored list when tapped.
    var songs: [Song]?

    @State private var confirmingRemove = false

    /// The button, hidden when the account may not download or the page has no songs and nothing is downloading.
    var body: some View {
        let hasSource = session.downloads.sources[source] != nil
        if session.account.canDownload && (hasSource || !(songs?.isEmpty ?? false)) {
            content
                .confirmationDialog(
                    Text("Remove Download?", bundle: #bundle),
                    isPresented: $confirmingRemove,
                    titleVisibility: .visible
                ) {
                    Button(role: .destructive) {
                        session.downloads.remove(source)
                    } label: {
                        Text("Remove Download", bundle: #bundle)
                    }
                    Button(role: .cancel) {
                    } label: {
                        Text("Cancel", bundle: #bundle)
                    }
                } message: {
                    Text("The songs stay in your library.", bundle: #bundle)
                }
        }
    }

    /// The button for the source's current state.
    @ViewBuilder
    private var content: some View {
        let hasSource = session.downloads.sources[source] != nil
        let summary = session.downloads.summary(of: source)
        if !hasSource {
            Button {
                session.downloads.add(source, songs: songsToDownload())
            } label: {
                Image(systemName: "arrow.down.circle")
            }
            .accessibilityLabel(Text("Download", bundle: #bundle))
            .accessibilityIdentifier("page.download")
        } else if summary.failed > 0 {
            Menu {
                Button {
                    session.downloads.retry(source)
                } label: {
                    Label {
                        Text("Try Again", bundle: #bundle)
                    } icon: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                removeEntry
            } label: {
                Image(systemName: "exclamationmark.circle")
            }
            .accessibilityLabel(Text("Some songs could not be downloaded", bundle: #bundle))
            .accessibilityIdentifier("page.download")
        } else if summary.isComplete {
            Menu {
                removeEntry
            } label: {
                Image(systemName: "checkmark.circle.fill")
            }
            .accessibilityLabel(Text("Downloaded", bundle: #bundle))
            .accessibilityIdentifier("page.download")
        } else {
            Button {
                confirmingRemove = true
            } label: {
                ZStack {
                    FetchProgressRing(percent: Int(((summary.fraction ?? 0) * 100).rounded()))
                    Image(systemName: "stop.fill")
                        .font(.system(size: 7, weight: .bold))
                }
            }
            .accessibilityLabel(Text("Stop Downloading", bundle: #bundle))
            .accessibilityIdentifier("page.download")
        }
    }

    /// The Remove Download entry of the menus.
    private var removeEntry: some View {
        Button(role: .destructive) {
            confirmingRemove = true
        } label: {
            Label {
                Text("Remove Download", bundle: #bundle)
            } icon: {
                Image(systemName: "trash")
            }
        }
        .tint(.red)
    }

    /// The songs to want when Download is tapped.
    private func songsToDownload() -> [Song] {
        if let songs, !songs.isEmpty {
            return songs
        }
        if let collection = source.collection, let stored = session.library.songs(in: collection), !stored.isEmpty {
            return stored
        }
        return songs ?? []
    }
}

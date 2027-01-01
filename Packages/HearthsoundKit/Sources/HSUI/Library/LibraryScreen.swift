// SPDX-License-Identifier: MPL-2.0
// LibraryScreen: the Library tab's list of the library's sections.
import Foundation
import HSScreens
import SwiftUI

/// The Library tab: links to Playlists, Artists, Albums, Songs, Liked and, where fetching is available, Fetches.
struct LibraryScreen: View {
    /// The signed-in session.
    let session: SessionModel

    /// The library list.
    var body: some View {
        List {
            Section {
                NavigationLink(value: Route.playlists) {
                    Label {
                        Text("Playlists", bundle: #bundle)
                    } icon: {
                        Image(systemName: "music.note.list")
                    }
                }
                NavigationLink(value: Route.artists) {
                    Label {
                        Text("Artists", bundle: #bundle)
                    } icon: {
                        Image(systemName: "music.mic")
                    }
                }
                NavigationLink(value: Route.albums) {
                    Label {
                        Text("Albums", bundle: #bundle)
                    } icon: {
                        Image(systemName: "square.stack")
                    }
                }
                NavigationLink(value: Route.songs) {
                    Label {
                        Text("Songs", bundle: #bundle)
                    } icon: {
                        Image(systemName: "music.note")
                    }
                }
                NavigationLink(value: Route.liked) {
                    Label {
                        Text("Liked", bundle: #bundle)
                    } icon: {
                        Image(systemName: "heart")
                    }
                }
                if session.account.canDownload || !session.downloads.sources.isEmpty {
                    NavigationLink(value: Route.downloaded) {
                        HStack(spacing: 8) {
                            Label {
                                Text("Downloaded", bundle: #bundle)
                            } icon: {
                                Image(systemName: "arrow.down.circle.fill")
                            }
                            Spacer(minLength: 4)
                            let unfinished = session.downloads.unfinishedCount
                            if unfinished > 0 {
                                Text(verbatim: "\(unfinished)")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("library.downloaded")
                }
                if session.showsFetches {
                    NavigationLink(value: Route.fetches) {
                        HStack(spacing: 8) {
                            Label {
                                Text("Fetches", bundle: #bundle)
                            } icon: {
                                Image(systemName: "arrow.down.circle")
                            }
                            Spacer(minLength: 4)
                            if session.fetches.count > 0 {
                                Text(verbatim: "\(session.fetches.count)")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("library.fetches")
                }
            }
            .listSectionSeparator(.hidden)
        }
        .listStyle(.plain)
        .pageBottomSpace(endsWithListRow: true)
        .tabRootTitle(Text("Library", bundle: #bundle), session: session)
        .sessionChrome(session)
    }
}

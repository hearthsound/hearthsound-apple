// SPDX-License-Identifier: MPL-2.0
// SearchScreen: the signed-in tab with search results, account and mini player.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import SwiftUI

/// The signed-in container: one Search tab and the tab bar mini player.
struct SignedInView: View {
    /// The signed-in session.
    let session: SessionModel

    /// The tab view with the mini player accessory.
    var body: some View {
        TabView {
            Tab {
                SearchScreen(session: session)
            } label: {
                Label {
                    Text("Search", bundle: #bundle)
                } icon: {
                    Image(systemName: "magnifyingglass")
                }
            }
        }
        .tabViewBottomAccessory(isEnabled: !session.playback.queue.items.isEmpty) {
            if let song = session.playback.currentQueueSong {
                MiniPlayer(session: session, song: song)
            }
        }
    }
}

/// The search tab: searchable song list, connection status, account button
/// and re-authentication sheet.
struct SearchScreen: View {
    /// The signed-in session.
    let session: SessionModel

    @State private var showAccount = false

    /// The search screen.
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let status = connectionStatusText {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.vertical, 4)
                }
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle(Text("Search", bundle: #bundle))
            .searchable(
                text: queryBinding,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text("Songs", bundle: #bundle)
            )
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAccount = true
                    } label: {
                        Image(systemName: "person.crop.circle")
                    }
                    .accessibilityLabel(Text("Account", bundle: #bundle))
                    .accessibilityIdentifier("account.button")
                }
            }
            .sheet(isPresented: $showAccount) {
                AccountView(session: session)
            }
            .sheet(isPresented: reauthenticationPresented) {
                if let model = session.reauthentication {
                    NavigationStack {
                        SignInView(model: model, onCancel: session.cancelReauthentication)
                    }
                }
            }
        }
    }

    /// The search field's binding into the search model.
    private var queryBinding: Binding<String> {
        Binding(
            get: { session.search.query },
            set: { session.search.query = $0 }
        )
    }

    /// Whether the session opened re-authentication.
    private var reauthenticationPresented: Binding<Bool> {
        Binding(
            get: { session.reauthentication != nil },
            set: { presented in
                if !presented, session.reauthentication != nil {
                    session.cancelReauthentication()
                }
            }
        )
    }

    /// The status line under the title when the server is not online.
    private var connectionStatusText: String? {
        switch session.connectionStatus {
        case .online:
            return nil
        case .offline:
            return String(localized: "Offline", bundle: #bundle)
        case .unreachable:
            return String(localized: "Server Not Reachable", bundle: #bundle)
        }
    }

    /// The screen body for the current search, update and session state.
    @ViewBuilder
    private var content: some View {
        if session.requiresUpdate {
            ContentUnavailableView {
                Label {
                    Text("Update the app", bundle: #bundle)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                Text(StatusMessage.appTooOld.text)
            }
        } else {
            switch session.search.state {
            case .idle:
                ContentUnavailableView {
                    Label {
                        Text("Search Your Music", bundle: #bundle)
                    } icon: {
                        Image(systemName: "magnifyingglass")
                    }
                } description: {
                    Text("Type a song name to search.", bundle: #bundle)
                }
            case .loading:
                ProgressView()
            case .results(let songs):
                resultsList(songs)
            case .empty:
                ContentUnavailableView {
                    Label {
                        Text("No Results", bundle: #bundle)
                    } icon: {
                        Image(systemName: "magnifyingglass")
                    }
                }
            case .failed:
                ContentUnavailableView {
                    Label {
                        Text("Could Not Search", bundle: #bundle)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                } description: {
                    Text("The server did not answer. Try again in a moment.", bundle: #bundle)
                } actions: {
                    Button {
                        retrySearch()
                    } label: {
                        Text("Try Again", bundle: #bundle)
                    }
                }
            }
        }
    }

    /// The list of matching songs with an incomplete-source footer when needed.
    private func resultsList(_ songs: [Song]) -> some View {
        List {
            Section {
                ForEach(songs, id: \.id) { song in
                    SongRow(
                        song: song,
                        acquisition: session.acquisitions.acquisitions[song.id],
                        playable: isPlayable(song),
                        loader: session.artwork
                    ) {
                        session.search.play(song)
                    }
                }
            } footer: {
                if session.search.incomplete {
                    HStack {
                        Text("Some music sources did not answer in time.", bundle: #bundle)
                        Spacer()
                        Button {
                            retrySearch()
                        } label: {
                            Text("Try Again", bundle: #bundle)
                        }
                    }
                }
            }
        }
    }

    /// Whether a row may start playback for the song.
    private func isPlayable(_ song: Song) -> Bool {
        if song.availability.isStored {
            return true
        }
        return session.search.canAcquire && AcquisitionService.isAvailable
    }

    /// Restarts the search with the current query.
    private func retrySearch() {
        let text = session.search.query
        session.search.query = ""
        session.search.query = text
    }
}

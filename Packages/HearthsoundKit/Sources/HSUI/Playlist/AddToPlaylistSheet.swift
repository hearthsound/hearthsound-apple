// SPDX-License-Identifier: MPL-2.0
// AddToPlaylistSheet: the sheet that adds a song or a collection to one of the listener's playlists.
import Foundation
import HSModel
import HSScreens
import SwiftUI

/// Makes an open sheet step aside when the server asks for a new sign-in.
///
/// The sheet dismisses itself, dropping unsaved text and edits, and counts
/// itself in the router so Sign In waits for it to close.
private struct YieldsToSignIn: ViewModifier {
    /// The signed-in session.
    let session: SessionModel

    @Environment(\.dismiss) private var dismiss
    @Environment(Router.self) private var router

    /// The content, counted while shown and dismissed when a sign-in is needed.
    ///
    /// - Parameter content: The sheet content.
    /// - Returns: The content with the sign-in behaviour.
    func body(content: Content) -> some View {
        content
            .onAppear {
                router.openSheets += 1
            }
            .onDisappear {
                router.openSheets = max(0, router.openSheets - 1)
            }
            .onChange(of: session.reauthentication != nil, initial: true) { _, needed in
                if needed {
                    dismiss()
                }
            }
    }
}

extension View {
    /// Makes this sheet dismiss itself and wait for Sign In when the server
    /// asks for a new sign-in.
    ///
    /// - Parameter session: The signed-in session.
    /// - Returns: The sheet content.
    func yieldsToSignIn(_ session: SessionModel) -> some View {
        modifier(YieldsToSignIn(session: session))
    }
}

/// The sheet that adds one song or one collection to a playlist: New Playlist
/// first, then the listener's own playlists.
struct AddToPlaylistSheet: View {
    /// The signed-in session.
    let session: SessionModel
    /// What is being added.
    let addition: PlaylistAddition

    @Environment(\.dismiss) private var dismiss
    @State private var part: LibraryPart<[Playlist]>
    @State private var showNewForm = false
    @State private var addingID: String?
    @State private var failures: [String: String] = [:]
    @State private var confirming: Playlist?
    @State private var playlistGone = false
    @State private var successCount = 0

    /// Creates the sheet and its part.
    init(session: SessionModel, addition: PlaylistAddition) {
        self.session = session
        self.addition = addition
        _part = State(initialValue: LibraryPart<[Playlist]>(
            stream: { [library = session.library] in library.playlists() },
            refresh: { [sync = session.sync] in await sync.refresh(.playlists) }
        ))
    }

    /// The sheet content.
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        showNewForm = true
                    } label: {
                        Label {
                            Text("New Playlist", bundle: #bundle)
                        } icon: {
                            Image(systemName: "plus")
                        }
                    }
                    .disabled(addingID != nil)
                    .accessibilityIdentifier("addToPlaylist.new")
                }
                Section {
                    if playlistGone {
                        Text("This playlist no longer exists.", bundle: #bundle)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    stateContent
                } header: {
                    Text("Your Playlists", bundle: #bundle)
                }
            }
            .navigationTitle(Text("Add to Playlist", bundle: #bundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Cancel", bundle: #bundle)
                    }
                    .disabled(addingID != nil)
                }
            }
            .task {
                await part.follow()
            }
            .sensoryFeedback(.success, trigger: successCount)
            .sheet(isPresented: $showNewForm) {
                NewPlaylistForm(session: session, addition: addition) { _ in
                    successCount += 1
                    dismiss()
                }
            }
            .alert(
                Text("Edit This Playlist?", bundle: #bundle),
                isPresented: confirmingPresented,
                presenting: confirming
            ) { playlist in
                Button(role: .cancel) {
                    confirming = nil
                } label: {
                    Text("Cancel", bundle: #bundle)
                }
                Button {
                    confirming = nil
                    Task { await performAdd(to: playlist) }
                } label: {
                    Text("Edit Playlist", bundle: #bundle)
                }
            } message: { playlist in
                Text(
                    "This playlist is generated by \(playlist.generatedBy ?? "") and refreshes daily. Editing it makes it yours: it stops refreshing and no longer expires.",
                    bundle: #bundle
                )
            }
            .interactiveDismissDisabled(addingID != nil)
            .yieldsToSignIn(session)
        }
    }

    /// Whether the generated-playlist question is up.
    private var confirmingPresented: Binding<Bool> {
        Binding(
            get: { confirming != nil },
            set: { presented in
                if !presented {
                    confirming = nil
                }
            }
        )
    }

    /// The playlists, a spinner, the failure with Try Again, or the empty state.
    @ViewBuilder
    private var stateContent: some View {
        switch part.phase {
        case .loading:
            loadingRow
        case .failed:
            failedRow
        case .notFound:
            Text("No Playlists Yet", bundle: #bundle)
                .foregroundStyle(.secondary)
        case .content(let playlists):
            let owned = playlists.filter { session.owns($0) }
            if owned.isEmpty {
                if part.refreshError != nil {
                    failedRow
                } else if playlists.contains(where: \.owner.isEmpty) {
                    // Stored by an older version of the app, without owners; the refresh brings them.
                    loadingRow
                } else {
                    Text("No Playlists Yet", bundle: #bundle)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(owned) { playlist in
                    Button {
                        requestAdd(to: playlist)
                    } label: {
                        HStack(spacing: 8) {
                            Text(playlist.name)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            if addingID == playlist.id {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(addingID != nil)
                    .accessibilityIdentifier("addToPlaylist.row.\(playlist.id)")
                    if let failure = failures[playlist.id] {
                        Text(verbatim: failure)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
    }

    /// The spinner while the playlists are read.
    private var loadingRow: some View {
        ProgressView()
            .frame(maxWidth: .infinity)
    }

    /// The failure with Try Again.
    private var failedRow: some View {
        VStack(spacing: 8) {
            Text("Could not load your playlists.", bundle: #bundle)
                .foregroundStyle(.secondary)
            Button {
                Task { await part.refresh() }
            } label: {
                Text("Try Again", bundle: #bundle)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Asks before touching a generated playlist; adds at once otherwise.
    ///
    /// - Parameter playlist: The playlist tapped.
    private func requestAdd(to playlist: Playlist) {
        if playlist.generatedBy != nil {
            confirming = playlist
        } else {
            Task { await performAdd(to: playlist) }
        }
    }

    /// Adds the item to one playlist, showing a failure in its row or closing on success.
    ///
    /// - Parameter playlist: The playlist to add to.
    private func performAdd(to playlist: Playlist) async {
        addingID = playlist.id
        failures[playlist.id] = nil
        playlistGone = false
        let failure = await session.playlists.add(addition, to: playlist.id)
        addingID = nil
        if let failure {
            if failure == .playlistGone {
                playlistGone = true
            } else {
                failures[playlist.id] = addFailureText(failure)
            }
            return
        }
        successCount += 1
        dismiss()
    }

    /// The failure text shown in the playlist's row.
    ///
    /// - Parameter failure: Why the add failed.
    /// - Returns: The message.
    private func addFailureText(_ failure: PlaylistActions.AddFailure) -> String {
        if failure == .additionNotFound, case .collection(.artist) = addition {
            return String(localized: "This artist is not in your library.", bundle: #bundle)
        }
        return String(localized: "Could not add this.", bundle: #bundle)
    }
}

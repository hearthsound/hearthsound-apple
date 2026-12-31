// SPDX-License-Identifier: MPL-2.0
// NewPlaylistForm: the sheet that names and creates a playlist.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// The sheet that creates a playlist from a typed name, optionally adding a
/// song or a collection to it.
struct NewPlaylistForm: View {
    /// The signed-in session.
    let session: SessionModel
    /// What to add to the new playlist, when anything.
    var addition: PlaylistAddition?
    /// Called with the created playlist once it is stored.
    let onCreated: (Playlist) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var isCreating = false
    @State private var failure: String?
    /// The playlist when it was created without what should be in it; the button then adds that again.
    @State private var created: Playlist?
    @FocusState private var isNameFocused: Bool

    /// The form.
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(text: $name) {
                        Text("Name", bundle: #bundle)
                    }
                    .textInputAutocapitalization(.words)
                    .focused($isNameFocused)
                    .submitLabel(.done)
                    .onSubmit {
                        Task { await create() }
                    }
                    .disabled(isCreating || created != nil)
                    .accessibilityIdentifier("newPlaylist.name")
                    if let failure {
                        Text(verbatim: failure)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("newPlaylist.failure")
                    }
                }
            }
            .formActions {
                AccentButton(Text(created == nil ? "Create" : "Try Again", bundle: #bundle), isBusy: isCreating) {
                    Task { await create() }
                }
                .primaryPill()
                .disabled(!Playlist.isValidName(name) || isCreating)
                .accessibilityIdentifier("newPlaylist.create")
            }
            .navigationTitle(Text("New Playlist", bundle: #bundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Text(created == nil ? "Cancel" : "Done", bundle: #bundle)
                    }
                    .disabled(isCreating)
                }
            }
            .onAppear {
                isNameFocused = true
            }
            .interactiveDismissDisabled(isCreating)
            .yieldsToSignIn(session)
        }
    }

    /// Creates the playlist and reports the outcome. After a creation without its songs, only adds them again.
    private func create() async {
        guard Playlist.isValidName(name), !isCreating else { return }
        isCreating = true
        failure = nil
        if let created, let addition {
            let error = await session.playlists.add(addition, to: created.id)
            isCreating = false
            if error == nil {
                onCreated(created)
                dismiss()
            } else {
                failure = Self.withoutSongsText
            }
            return
        }
        let outcome = await session.playlists.create(name: name, adding: addition)
        isCreating = false
        switch outcome {
        case .created(let playlist):
            onCreated(playlist)
            dismiss()
        case .createdWithoutSongs(let playlist):
            created = playlist
            failure = Self.withoutSongsText
        case .failed:
            failure = String(localized: "Could not create the playlist.", bundle: #bundle)
        }
    }
    /// The message when the playlist exists but its songs could not be added.
    private static var withoutSongsText: String {
        String(localized: "The playlist was created, but the songs could not be added.", bundle: #bundle)
    }
}

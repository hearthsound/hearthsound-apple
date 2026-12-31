// SPDX-License-Identifier: MPL-2.0
// NewPlaylistForm: the sheet that names and creates a playlist.
import Foundation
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

    /// The form.
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(text: $name) {
                        Text("Name", bundle: #bundle)
                    }
                    .textInputAutocapitalization(.words)
                    .disabled(isCreating)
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
                Button {
                    Task { await create() }
                } label: {
                    HStack(spacing: 8) {
                        Text("Create", bundle: #bundle)
                        if isCreating {
                            ProgressView()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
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
                        Text("Cancel", bundle: #bundle)
                    }
                    .disabled(isCreating)
                }
            }
            .yieldsToSignIn(session)
        }
    }

    /// Creates the playlist and reports the outcome.
    private func create() async {
        guard Playlist.isValidName(name), !isCreating else { return }
        isCreating = true
        failure = nil
        let outcome = await session.playlists.create(name: name, adding: addition)
        isCreating = false
        switch outcome {
        case .created(let playlist):
            onCreated(playlist)
            dismiss()
        case .createdWithoutSongs:
            failure = String(
                localized: "The playlist was created, but the songs could not be added.",
                bundle: #bundle
            )
        case .failed:
            failure = String(localized: "Could not create the playlist.", bundle: #bundle)
        }
    }
}

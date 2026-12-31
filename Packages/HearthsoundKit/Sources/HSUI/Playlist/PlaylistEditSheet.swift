// SPDX-License-Identifier: MPL-2.0
// PlaylistEditSheet: rename, reorder and remove the songs of one playlist.
import Foundation
import HSDesign
import HSModel
import HSScreens
import SwiftUI

/// The sheet that edits a playlist: its name and its songs, with delete and
/// drag handles.
struct PlaylistEditSheet: View {
    /// The signed-in session.
    let session: SessionModel
    /// The edit model, made by the playlist page.
    let model: PlaylistEditModel
    /// Called once the edit is stored.
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false
    @State private var failure: String?

    /// The sheet content.
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(text: Binding(
                        get: { model.name },
                        set: { model.name = $0 }
                    )) {
                        Text("Name", bundle: #bundle)
                    }
                    .textInputAutocapitalization(.words)
                    .disabled(isSaving)
                    .accessibilityIdentifier("playlistEdit.name")
                    if let failure {
                        Text(verbatim: failure)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("playlistEdit.failure")
                    }
                }
                Section {
                    ForEach(model.rows) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.song.title)
                                .lineLimit(1)
                            Text(row.song.artistLine)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .onDelete { offsets in
                        model.delete(at: offsets)
                    }
                    .onMove { source, destination in
                        model.move(from: source, to: destination)
                    }
                }
                .disabled(isSaving)
            }
            .environment(\.editMode, .constant(.active))
            .accessibilityIdentifier("playlistEdit.songs")
            .formActions {
                AccentButton(Text("Done", bundle: #bundle), isBusy: isSaving) {
                    Task { await save() }
                }
                .primaryPill()
                .disabled(isSaving || !Playlist.isValidName(model.name))
                .accessibilityIdentifier("playlistEdit.done")
            }
            .navigationTitle(Text("Edit Playlist", bundle: #bundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Cancel", bundle: #bundle)
                    }
                    .disabled(isSaving)
                }
            }
            .interactiveDismissDisabled(isSaving)
            .yieldsToSignIn(session)
        }
    }

    /// Saves the edit and reports its outcome in the sheet.
    private func save() async {
        guard !isSaving else { return }
        isSaving = true
        failure = nil
        let outcome = await model.save()
        isSaving = false
        switch outcome {
        case .saved:
            onSaved()
            dismiss()
        case .changedElsewhere:
            failure = String(
                localized: "This playlist changed somewhere else. Close and try again.",
                bundle: #bundle
            )
        case .orderNotSaved:
            failure = String(localized: "Could not save the new order. The other changes are saved.", bundle: #bundle)
        case .failed:
            failure = String(localized: "Could not save the playlist.", bundle: #bundle)
        }
    }
}

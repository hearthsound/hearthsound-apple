// SPDX-License-Identifier: MPL-2.0
// PlaylistEditModel: rename, reorder and remove songs of one playlist, guarded against outside changes.
import Foundation
import HSModel
import Observation

/// One row of the playlist edit: the entry at its base position.
package struct PlaylistEditRow: Identifiable, Hashable, Sendable {
    /// The entry's base position in the playlist, unique even with a song twice.
    package let id: Int
    /// The song the entry plays.
    package let song: Song

    /// Creates an edit row.
    package init(id: Int, song: Song) {
        self.id = id
        self.song = song
    }
}

/// The working copy of one playlist while the listener renames, reorders and
/// removes its songs.
///
/// `save()` re-reads the playlist first: if it changed elsewhere, nothing is
/// written. Removals and the name go in one `updatePlaylist`, then the order
/// goes in one `reorderPlaylist`; a retry after a failed reorder does not
/// remove anything twice.
@MainActor
@Observable
package final class PlaylistEditModel: Identifiable {
    /// What saving the edit did.
    package enum SaveOutcome: Equatable, Sendable {
        /// The edit is stored.
        case saved
        /// The playlist changed elsewhere; nothing was written.
        case changedElsewhere
        /// The name and the removals are stored, but the new order is not.
        case orderNotSaved(HSError)
        /// A request failed; nothing was written.
        case failed(HSError)
    }

    /// The playlist's client id.
    package let playlistID: String
    /// The typed name.
    package var name: String
    /// The rows in their current order.
    package private(set) var rows: [PlaylistEditRow]

    private let isGenerated: Bool
    private var baseName: String
    private var baseIDs: [String]
    private var removed: [Int] = []
    private let actions: PlaylistActions

    /// Creates the edit model of one playlist.
    ///
    /// - Parameters:
    ///   - playlist: The playlist being edited.
    ///   - songs: Its songs, in order.
    ///   - actions: The playlist writes.
    package init(playlist: Playlist, songs: [Song], actions: PlaylistActions) {
        self.playlistID = playlist.id
        self.isGenerated = playlist.generatedBy != nil
        self.baseName = playlist.name
        self.name = playlist.name
        self.baseIDs = songs.map(\.id)
        self.rows = songs.enumerated().map { PlaylistEditRow(id: $0.offset, song: $0.element) }
        self.actions = actions
    }

    /// Removes the rows at the given positions.
    ///
    /// - Parameter offsets: Positions in `rows`.
    package func delete(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) where rows.indices.contains(index) {
            remove(rowID: rows[index].id)
        }
    }

    /// Moves rows to a new place.
    ///
    /// - Parameters:
    ///   - source: The positions being moved.
    ///   - destination: The insertion position before the move.
    package func move(from source: IndexSet, to destination: Int) {
        var updated = rows
        let moving = source.sorted().map { updated[$0] }
        for index in source.sorted(by: >) {
            updated.remove(at: index)
        }
        let removedBefore = source.filter { $0 < destination }.count
        let insertion = min(max(destination - removedBefore, 0), updated.count)
        updated.insert(contentsOf: moving, at: insertion)
        rows = updated
    }

    /// Removes one row by its base position, recording the removal.
    ///
    /// - Parameter rowID: The row's id, its base position.
    package func remove(rowID: Int) {
        guard let index = rows.firstIndex(where: { $0.id == rowID }) else { return }
        rows.remove(at: index)
        removed.append(rowID)
    }

    /// Saves the edit as described on the type.
    ///
    /// - Returns: What saving did.
    package func save() async -> SaveOutcome {
        switch await actions.liveSongs(of: playlistID) {
        case .failure(let error):
            return .failed(error)
        case .success(let live):
            guard live.map(\.id) == baseIDs else {
                await actions.refreshPlaylist(playlistID)
                return .changedElsewhere
            }
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameChanged = trimmed != baseName
        let removes = removed.sorted()
        let writesFirst = nameChanged || !removes.isEmpty
        if writesFirst {
            guard Playlist.isValidName(trimmed) else { return .failed(.invalid(detail: nil)) }
            let error = await actions.update(
                id: playlistID,
                name: nameChanged ? trimmed : nil,
                removing: removes,
                isGenerated: isGenerated
            )
            if let error {
                return .failed(error)
            }
            rebaseAfterRemovals()
        }
        let order = rows.map(\.id)
        if order != Array(0..<rows.count) {
            if let error = await actions.reorder(playlistID, order: order, isGenerated: isGenerated) {
                return writesFirst ? .orderNotSaved(error) : .failed(error)
            }
            rebaseAfterReorder()
        }
        return .saved
    }

    /// Re-numbers the rows after removals: the ids follow the remaining base
    /// order, which is the server's order now, so a retry removes nothing twice.
    private func rebaseAfterRemovals() {
        let stillThere = rows.map(\.id).sorted()
        var position: [Int: Int] = [:]
        for (newID, old) in stillThere.enumerated() {
            position[old] = newID
        }
        rows = rows.compactMap { row in
            guard let newID = position[row.id] else { return nil }
            return PlaylistEditRow(id: newID, song: row.song)
        }
        baseIDs = rows.sorted { $0.id < $1.id }.map(\.song.id)
        baseName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        removed = []
    }

    /// Re-numbers the rows after a reorder: the ids follow the display order,
    /// which is the server's order now.
    private func rebaseAfterReorder() {
        rows = rows.enumerated().map { offset, row in
            PlaylistEditRow(id: offset, song: row.song)
        }
        baseIDs = rows.map(\.song.id)
        baseName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        removed = []
    }
}

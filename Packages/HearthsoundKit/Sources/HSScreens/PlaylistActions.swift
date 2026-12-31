// SPDX-License-Identifier: MPL-2.0
// PlaylistActions: creating, filling and deleting playlists through the session's clients.
import Foundation
import HSNativeAPI
import HSModel
import HSRestAPI
import HSTransport

/// What is added to a playlist: one song or a whole collection.
public enum PlaylistAddition: Hashable, Identifiable, Sendable {
    /// One song.
    case song(Song)
    /// A whole album, artist or playlist.
    case collection(SongCollection)

    /// The addition itself, so a sheet can be presented for it.
    public var id: Self { self }
}

/// The playlist writes the listener makes: creating, adding to and deleting playlists.
///
/// Each call returns its error and reports 401 through `onUnauthorized`. After a
/// write the playlist and the affected lists are refreshed, and a debounced
/// library refresh follows when songs were added, removed or deleted.
@MainActor
package final class PlaylistActions {
    /// What creating a playlist did.
    package enum CreateOutcome: Sendable {
        /// The playlist was created, with its songs when any were asked for.
        case created(Playlist)
        /// The playlist was created, but adding its collection's songs failed.
        case createdWithoutSongs(Playlist)
        /// The playlist was not created.
        case failed(HSError)
    }

    /// Why adding to a playlist failed.
    package enum AddFailure: Equatable, Sendable {
        /// The playlist was deleted elsewhere.
        case playlistGone
        /// The playlist exists, but the server does not hold what should be added.
        case additionNotFound
        /// Any other error.
        case failed(HSError)
    }

    /// Called when the server asks for a new sign-in.
    package var onUnauthorized: (() -> Void)?
    /// Called when a song joined the library because it was added to a playlist.
    package var onChange: ((EntityChange) -> Void)?

    private var native: NativeAPI
    private var rest: RestClient
    private var sync: LibrarySync

    /// Creates the actions over the session's clients and sync.
    ///
    /// - Parameters:
    ///   - native: The native API client.
    ///   - rest: The REST client.
    ///   - sync: The library sync that refreshes what changed.
    package init(native: NativeAPI, rest: RestClient, sync: LibrarySync) {
        self.native = native
        self.rest = rest
        self.sync = sync
    }

    /// Replaces the clients after a key change.
    ///
    /// - Parameters:
    ///   - native: The new native API client.
    ///   - rest: The new REST client.
    package func update(native: NativeAPI, rest: RestClient) {
        self.native = native
        self.rest = rest
    }

    /// Creates a playlist, optionally with a song or a whole collection in it.
    ///
    /// A song travels with the create request. A collection is added in a
    /// second request; when that fails the empty playlist stays.
    ///
    /// - Parameters:
    ///   - name: The typed name.
    ///   - addition: What to add, when anything.
    /// - Returns: The created playlist, or why it failed.
    package func create(name: String, adding addition: PlaylistAddition?) async -> CreateOutcome {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Playlist.isValidName(trimmed) else {
            return .failed(.invalid(detail: nil))
        }
        do {
            var songIDs: [String] = []
            if case .song(let song)? = addition {
                songIDs = [song.id]
            }
            let playlist = try await rest.createPlaylist(name: trimmed, songIDs: songIDs)
            for id in songIDs {
                onChange?(EntityChange(id: id, inLibrary: true))
            }
            _ = await sync.refreshPlaylist(playlist.id)
            if case .collection(let collection)? = addition {
                do {
                    try await native.addToPlaylist(id: playlist.id, collection: collection)
                    _ = await sync.refreshPlaylist(playlist.id)
                    sync.apply(.libraryChanged)
                    return .created(playlist)
                } catch {
                    _ = map(error)
                    return .createdWithoutSongs(playlist)
                }
            }
            if case .song? = addition {
                sync.apply(.libraryChanged)
            }
            return .created(playlist)
        } catch {
            return .failed(map(error))
        }
    }

    /// Adds a song or a whole collection to a playlist.
    ///
    /// - Parameters:
    ///   - addition: What to add.
    ///   - id: The playlist's client id.
    /// - Returns: Why it failed, or nil on success.
    package func add(_ addition: PlaylistAddition, to id: String) async -> AddFailure? {
        do {
            switch addition {
            case .song(let song):
                try await rest.updatePlaylist(id: id, adding: [song.id])
                onChange?(EntityChange(id: song.id, inLibrary: true))
            case .collection(let collection):
                try await native.addToPlaylist(id: id, collection: collection)
            }
            _ = await sync.refreshPlaylist(id)
            sync.apply(.libraryChanged)
            return nil
        } catch {
            let mapped = map(error)
            guard mapped == .notFound else { return .failed(mapped) }
            return await sync.refreshPlaylist(id) == .notFound ? .playlistGone : .additionNotFound
        }
    }

    /// Changes a playlist's name, sharing or songs in one request, then
    /// refreshes the playlist and the affected lists.
    ///
    /// - Parameters:
    ///   - id: The playlist's client id.
    ///   - name: The new name, when it changes.
    ///   - isPublic: The new sharing state, when it changes.
    ///   - adding: Song ids to append.
    ///   - removing: Zero-based positions to remove.
    ///   - isGenerated: Whether a service generated the playlist. The change makes it the listener's own,
    ///     and its songs join the library.
    /// - Returns: The error, or nil on success.
    package func update(
        id: String,
        name: String? = nil,
        isPublic: Bool? = nil,
        adding: [String] = [],
        removing: [Int] = [],
        isGenerated: Bool = false
    ) async -> HSError? {
        do {
            try await rest.updatePlaylist(
                id: id,
                name: name,
                isPublic: isPublic,
                adding: adding,
                removing: removing
            )
        } catch {
            return await failed(error, writing: id)
        }
        _ = await sync.refreshPlaylist(id)
        if name != nil {
            _ = await sync.refreshAfterChange(.recent)
        }
        if !adding.isEmpty || !removing.isEmpty || isGenerated {
            sync.apply(.libraryChanged)
        }
        return nil
    }

    /// Stores a playlist's new order in one request, then refreshes it.
    ///
    /// - Parameters:
    ///   - id: The playlist's client id.
    ///   - order: The current zero-based positions, in their new order.
    ///   - isGenerated: Whether a service generated the playlist; see `update`.
    /// - Returns: The error, or nil on success.
    package func reorder(_ id: String, order: [Int], isGenerated: Bool = false) async -> HSError? {
        do {
            try await native.reorderPlaylist(id: id, order: order)
        } catch {
            return await failed(error, writing: id)
        }
        _ = await sync.refreshPlaylist(id)
        if isGenerated {
            sync.apply(.libraryChanged)
        }
        return nil
    }

    /// Shares a playlist on the server or stops sharing it, then refreshes it.
    ///
    /// - Parameters:
    ///   - isPublic: The new sharing state.
    ///   - playlist: The playlist to share.
    /// - Returns: The error, or nil on success.
    package func setPublic(_ isPublic: Bool, of playlist: Playlist) async -> HSError? {
        await update(id: playlist.id, isPublic: isPublic, isGenerated: playlist.generatedBy != nil)
    }

    /// Keeps a generated playlist: it still refreshes, but no longer expires, and its songs join the library.
    ///
    /// - Parameter playlist: The playlist to keep.
    /// - Returns: The error, or nil on success.
    package func keep(_ playlist: Playlist) async -> HSError? {
        do {
            try await rest.keepPlaylist(id: playlist.id)
        } catch {
            return await failed(error, writing: playlist.id)
        }
        _ = await sync.refreshPlaylist(playlist.id)
        sync.apply(.libraryChanged)
        return nil
    }

    /// Reads one playlist's songs from the server.
    ///
    /// - Parameter id: The playlist's client id.
    /// - Returns: The songs, or the error.
    package func liveSongs(of id: String) async -> Result<[Song], HSError> {
        do {
            return .success(try await native.songs(in: .playlist(id)))
        } catch {
            return .failure(await failed(error, writing: id))
        }
    }

    /// Refreshes one playlist without changing it.
    ///
    /// - Parameter id: The playlist's client id.
    package func refreshPlaylist(_ id: String) async {
        _ = await sync.refreshPlaylist(id)
    }

    /// Builds the edit model of one playlist.
    ///
    /// - Parameters:
    ///   - playlist: The playlist being edited.
    ///   - songs: Its songs, in order.
    /// - Returns: The edit model.
    package func edit(_ playlist: Playlist, songs: [Song]) -> PlaylistEditModel {
        PlaylistEditModel(playlist: playlist, songs: songs, actions: self)
    }

    /// Deletes a playlist. One that is already gone counts as deleted.
    ///
    /// Returns as soon as the server answered, so the page can close; the stored lists follow on their own.
    ///
    /// - Parameter playlist: The playlist to delete.
    /// - Returns: The error, or nil on success.
    package func delete(_ playlist: Playlist) async -> HSError? {
        do {
            try await rest.deletePlaylist(id: playlist.id)
        } catch {
            let mapped = map(error)
            guard mapped == .notFound else { return mapped }
        }
        Task { [sync] in
            await sync.playlistDeleted(playlist.id)
        }
        return nil
    }

    /// Maps the error of a request about one playlist. When the server does not know the playlist any more,
    /// the stored lists are read again, so its page says so.
    ///
    /// - Parameters:
    ///   - error: The thrown error.
    ///   - id: The playlist's client id.
    /// - Returns: The mapped error.
    private func failed(_ error: Error, writing id: String) async -> HSError {
        let mapped = map(error)
        if mapped == .notFound {
            _ = await sync.refreshPlaylist(id)
        }
        return mapped
    }

    /// Reports 401 and maps any error to `HSError`.
    ///
    /// - Parameter error: The thrown error.
    /// - Returns: The mapped error.
    private func map(_ error: Error) -> HSError {
        let mapped = (error as? HSError) ?? .unreachable
        if mapped == .unauthorized {
            onUnauthorized?()
        }
        return mapped
    }
}

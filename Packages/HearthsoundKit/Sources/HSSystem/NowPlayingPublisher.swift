// SPDX-License-Identifier: MPL-2.0
// NowPlayingPublisher: publishes playback state and handles remote commands through Now Playing.
import Foundation
import HSModel
import HSPlayback
import NowPlaying
import Observation

/// The observable session model that the Now Playing framework observes.
@Observable
@MainActor
final class NowPlayingRepresentable: MediaSessionRepresentable {
    /// The stable session identity.
    let id = "app.hearthsound.Hearthsound.session"
    /// The currently published music content, or nil when cleared.
    var content: (any MediaContentRepresentable)?
    /// The current playback snapshot, or nil when cleared.
    var playbackSnapshot: MediaPlaybackSnapshot?
    /// The remote commands the system may send.
    var commands: [MediaCommand] = []
}

/// Publishes the current song and playback state to the system's Now Playing
/// surfaces and forwards their commands to the command handler.
@MainActor
public final class NowPlayingPublisher: SystemMediaPublishing {
    /// The command handler for lock-screen and headphone commands.
    public var commands: (any MediaCommandHandling)?

    private let representable: NowPlayingRepresentable
    private let session: MediaSession<NowPlayingRepresentable>
    private var requestedPrimary = false
    private var publishedShuffle = false
    private var publishedRepeat: RepeatMode = .off
    private var publishedAllowsShuffle = true
    private var publishedAllowsRepeatAll = true
    private var publishedCommandRevision = 0

    /// Creates a publisher with nothing published yet.
    public init() {
        let representable = NowPlayingRepresentable()
        self.representable = representable
        self.session = MediaSession(representable)
        representable.commands = makeCommands(
            shuffle: false,
            repeatMode: .off,
            allowsShuffle: true,
            allowsRepeatAll: true
        )
    }

    /// Publishes a state, or clears the Now Playing surfaces when nil.
    ///
    /// Requests to become the primary Now Playing session on the first
    /// published playing state.
    ///
    /// - Parameter state: The state to show, or nil to clear.
    public func publish(_ state: NowPlayingState?) {
        guard let state else {
            representable.content = nil
            representable.playbackSnapshot = nil
            return
        }
        let song = state.song
        let duration = state.duration.map { MediaDuration.finite($0) }
        representable.content = MusicContent(
            id: song.id,
            songTitle: song.title,
            artistName: song.artistLine,
            albumName: song.albumTitle ?? "",
            type: .audio,
            duration: duration,
            artwork: makeArtwork(for: state)
        )
        let playbackState: MediaPlaybackSnapshot.PlaybackState
        switch state.phase {
        case .playing:
            playbackState = .playing(rate: 1.0)
        case .paused:
            playbackState = .paused
        case .buffering:
            playbackState = .buffering
        }
        representable.playbackSnapshot = MediaPlaybackSnapshot(
            state: playbackState,
            defaultPlaybackRate: 1.0,
            elapsedTime: state.position,
            timestamp: state.date
        )
        if state.isShuffled != publishedShuffle
            || state.repeatMode != publishedRepeat
            || state.allowsShuffle != publishedAllowsShuffle
            || state.allowsRepeatAll != publishedAllowsRepeatAll
            || state.commandRevision != publishedCommandRevision {
            publishedShuffle = state.isShuffled
            publishedRepeat = state.repeatMode
            publishedAllowsShuffle = state.allowsShuffle
            publishedAllowsRepeatAll = state.allowsRepeatAll
            publishedCommandRevision = state.commandRevision
            representable.commands = makeCommands(
                shuffle: publishedShuffle,
                repeatMode: publishedRepeat,
                allowsShuffle: publishedAllowsShuffle,
                allowsRepeatAll: publishedAllowsRepeatAll
            )
        }
        if !requestedPrimary && state.phase == .playing {
            requestedPrimary = true
            Task { [session] in
                try? await session.requestToBecomeApplicationPrimary()
            }
        }
    }

    /// Builds the remote commands for the given shuffle and repeat state.
    private func makeCommands(
        shuffle: Bool,
        repeatMode: RepeatMode,
        allowsShuffle: Bool,
        allowsRepeatAll: Bool
    ) -> [MediaCommand] {
        [
            .play { [weak self] in
                await self?.perform { $0.play() }
            },
            .pause { [weak self] in
                await self?.perform { $0.pause() }
            },
            .togglePlayPause { [weak self] in
                await self?.perform { $0.togglePlayPause() }
            },
            .next { [weak self] in
                await self?.perform { $0.next() }
            },
            .previous { [weak self] in
                await self?.perform { $0.previous() }
            },
            .seekToPosition { [weak self] position in
                await self?.perform { $0.seek(to: position) }
            },
            .changeShuffleMode(
                current: shuffle ? .items : .off,
                supported: allowsShuffle ? [.off, .items] : [.off]
            ) { [weak self] mode in
                await self?.perform { $0.setShuffle(mode == .items) }
            },
            .changeRepeatMode(
                current: Self.nowPlayingRepeat(repeatMode),
                supported: allowsRepeatAll ? [.off, .one, .all] : [.off, .one]
            ) { [weak self] mode in
                await self?.perform { $0.setRepeatMode(Self.repeatMode(from: mode)) }
            },
        ]
    }

    /// Maps the app's repeat mode to the system's.
    private static func nowPlayingRepeat(_ mode: RepeatMode) -> MediaCommand.RepeatMode {
        switch mode {
        case .off: return .off
        case .one: return .one
        case .all: return .all
        }
    }

    /// Maps the system's repeat mode to the app's.
    private static func repeatMode(from mode: MediaCommand.RepeatMode) -> RepeatMode {
        switch mode {
        case .off: return .off
        case .one: return .one
        case .all: return .all
        @unknown default: return .off
        }
    }

    /// Builds an artwork provider that fetches the image when the system asks.
    private func makeArtwork(for state: NowPlayingState) -> Artwork? {
        guard let provider = state.artwork else { return nil }
        return Artwork(id: "\(state.song.id)-artwork") { _ in
            guard let data = await provider(), !data.isEmpty else {
                throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable
            }
            return try ArtworkRepresentation(data: data)
        }
    }

    /// Runs one command against the current handler on the main actor.
    private func perform(_ action: @MainActor (any MediaCommandHandling) -> Void) async {
        if let commands {
            action(commands)
        }
    }
}

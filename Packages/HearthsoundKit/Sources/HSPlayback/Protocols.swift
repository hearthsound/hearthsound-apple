// SPDX-License-Identifier: MPL-2.0
// Protocols: the public audio engine, byte source, session and media publishing seams.
import Foundation
import HSModel

/// A playable item handed to an audio engine.
public struct EngineItem: Sendable {
    /// The play generation token; events carrying another token are stale.
    public let token: Int
    /// The source the decoder reads from.
    public let source: any ByteSource
    /// The MIME type of the audio in the source.
    public let contentType: String
    /// The song position at which the source begins.
    public let timeBase: TimeInterval

    /// Creates an engine item.
    public init(token: Int, source: any ByteSource, contentType: String, timeBase: TimeInterval) {
        self.token = token
        self.source = source
        self.contentType = contentType
        self.timeBase = timeBase
    }
}

/// An event an audio engine reports.
public struct EngineEvent: Sendable {
    /// What the engine reports.
    public enum Kind: Sendable, Equatable {
        /// The engine has too little audio to play and is waiting.
        case buffering
        /// Playback started or resumed.
        case playing
        /// Playback paused.
        case paused
        /// The song position, with the received extent for a growing stream when known.
        case position(TimeInterval, received: TimeInterval?)
        /// The source duration.
        case duration(TimeInterval)
        /// The source reached its end.
        case ended
        /// The item prepared with `setNext` is now heard.
        case advanced
        /// The better file given with `replaceCurrent` is now heard; the token stays the same.
        case replaced
        /// The engine failed.
        case failed(HSError)
    }

    /// The token of the loaded item the event belongs to.
    public let token: Int
    /// What happened.
    public let kind: Kind

    /// Creates an engine event.
    public init(token: Int, kind: Kind) {
        self.token = token
        self.kind = kind
    }
}

/// A lock-protected relay that gives each consumer a fresh event stream.
public final class EventRelay<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<Element>.Continuation?

    /// Creates an empty relay with no consumer.
    public init() {}

    /// Finishes the previous stream and returns a fresh one for the caller.
    public func stream() -> AsyncStream<Element> {
        let (stream, newContinuation) = AsyncStream<Element>.makeStream()
        lock.lock()
        let previous = continuation
        continuation = newContinuation
        lock.unlock()
        previous?.finish()
        return stream
    }

    /// Sends one event to the current consumer, dropping it when there is none.
    public func yield(_ element: Element) {
        lock.lock()
        let current = continuation
        lock.unlock()
        current?.yield(element)
    }

    /// Finishes the current stream and drops future events.
    public func finish() {
        lock.lock()
        let current = continuation
        continuation = nil
        lock.unlock()
        current?.finish()
    }
}

/// An audio engine that decodes and renders one loaded item and, when given
/// one, the item that follows it without a gap.
public protocol AudioEngine: AnyObject, Sendable {
    /// Returns a fresh event stream for the caller.
    func events() -> AsyncStream<EngineEvent>
    /// Loads an item and starts it at a song position, playing or paused.
    func load(_ item: EngineItem, at position: TimeInterval, playing: Bool) async
    /// Resumes playback.
    func play() async
    /// Pauses playback.
    func pause() async
    /// Seeks to a song position; returns false when the token is not the one being
    /// heard or the position is not in the source.
    func seek(to position: TimeInterval, token: Int) async -> Bool
    /// Prepares the item that follows the loaded one without a gap, or removes it.
    func setNext(_ item: EngineItem?) async
    /// Moves the loaded song over to a better file while it plays, and reports `replaced` once that is heard.
    ///
    /// Playback never waits for the better file. One that fails, or comes too late, is dropped without a report.
    ///
    /// - Parameters:
    ///   - item: The better file, with the loaded item's token.
    ///   - shift: What to add to a position in the loaded file to get the same moment in the better one.
    func replaceCurrent(with item: EngineItem, shift: TimeInterval) async
    /// Stops playback and releases the loaded item.
    func stop() async
    /// Recreates the output after the system's media services restarted.
    func reset() async
}

/// A source of encoded audio bytes for the decoder.
///
/// Calls block and must be used only from the decoder's thread, except
/// `receivedBytes`, `isComplete` and `close`, which are safe from any thread.
public protocol ByteSource: AnyObject, Sendable {
    /// Whether the source supports random access and a known length.
    var isRandomAccess: Bool { get }
    /// The total length in bytes; random access sources block until it is known.
    func length() throws -> Int64
    /// Reads bytes at an offset into the buffer; returns 0 at the end.
    func read(
        at offset: Int64,
        into buffer: UnsafeMutableRawBufferPointer,
        isCancelled: @Sendable () -> Bool
    ) throws -> Int
    /// Wakes blocked readers so they can observe cancellation.
    func wakeReaders()
    /// How many bytes have been received so far.
    var receivedBytes: Int64 { get }
    /// Whether the source has ended cleanly and all bytes were received.
    var isComplete: Bool { get }
    /// Wakes blocked readers with `HSError.cancelled` and removes the source's file.
    func close()
}

extension ByteSource {
    /// Reads bytes at an offset without cancellation checking.
    public func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        try read(at: offset, into: buffer, isCancelled: { false })
    }
}

/// An event from the audio session.
public enum AudioSessionEvent: Sendable, Equatable {
    /// The system interrupted playback.
    case interrupted
    /// The system recommends whether to resume after an interruption.
    case resumeRecommended(Bool)
    /// The output route was lost, such as removed headphones.
    case outputLost
    /// The system's media services restarted.
    case servicesReset
}

/// Controls the audio session.
@MainActor
public protocol AudioSessionControlling: AnyObject {
    /// Returns a fresh event stream for the caller.
    func events() -> AsyncStream<AudioSessionEvent>
    /// Activates the audio session.
    func activate() async throws
    /// Deactivates the audio session.
    func deactivate()
}

/// The commands the system sends from the lock screen and headphones.
@MainActor
public protocol MediaCommandHandling: AnyObject {
    /// Starts or resumes playback.
    func play()
    /// Pauses playback.
    func pause()
    /// Toggles play and pause.
    func togglePlayPause()
    /// Moves to the next song.
    func next()
    /// Restarts the song or moves to the previous one.
    func previous()
    /// Seeks to a position.
    func seek(to position: TimeInterval)
    /// Turns shuffle on or off.
    func setShuffle(_ isShuffled: Bool)
    /// Changes what plays at the end of a song.
    func setRepeatMode(_ repeatMode: RepeatMode)
}

/// The state published to the system's Now Playing surfaces.
public enum NowPlayingPhase: Sendable, Equatable {
    /// Playing.
    case playing
    /// Paused.
    case paused
    /// Waiting for audio or resolving or acquiring the song.
    case buffering
}

/// What the system's Now Playing surfaces show for the current song.
public struct NowPlayingState: Sendable {
    /// The current song.
    public let song: Song
    /// Whether it is playing, paused or buffering.
    public let phase: NowPlayingPhase
    /// The position at `date`.
    public let position: TimeInterval
    /// The total duration, when known.
    public let duration: TimeInterval?
    /// The time the position was taken.
    public let date: Date
    /// Whether the queue plays in shuffled order.
    public let isShuffled: Bool
    /// What plays at the end of a song.
    public let repeatMode: RepeatMode
    /// Whether shuffle can be turned on now; false during a station.
    public let allowsShuffle: Bool
    /// Whether Repeat All can be turned on now; false during a station.
    public let allowsRepeatAll: Bool
    /// Raised when a remote command was refused, so the system rebuilds its
    /// buttons with the current state.
    public let commandRevision: Int
    /// Loads the artwork bytes, when artwork is available.
    public let artwork: (@Sendable () async -> Data?)?

    /// Creates a Now Playing state.
    ///
    /// - Parameters:
    ///   - song: The current song.
    ///   - phase: Whether it is playing, paused or buffering.
    ///   - position: The position at the date.
    ///   - duration: The total duration, when known.
    ///   - date: The time the position was taken.
    ///   - isShuffled: Whether the queue plays shuffled.
    ///   - repeatMode: What plays at the end of a song.
    ///   - allowsShuffle: Whether shuffle can be turned on now.
    ///   - allowsRepeatAll: Whether Repeat All can be turned on now.
    ///   - commandRevision: Counts refused remote commands.
    ///   - artwork: Loads the artwork bytes, when artwork is available.
    public init(
        song: Song,
        phase: NowPlayingPhase,
        position: TimeInterval,
        duration: TimeInterval?,
        date: Date,
        isShuffled: Bool = false,
        repeatMode: RepeatMode = .off,
        allowsShuffle: Bool = true,
        allowsRepeatAll: Bool = true,
        commandRevision: Int = 0,
        artwork: (@Sendable () async -> Data?)? = nil
    ) {
        self.song = song
        self.phase = phase
        self.position = position
        self.duration = duration
        self.date = date
        self.isShuffled = isShuffled
        self.repeatMode = repeatMode
        self.allowsShuffle = allowsShuffle
        self.allowsRepeatAll = allowsRepeatAll
        self.commandRevision = commandRevision
        self.artwork = artwork
    }
}

/// What happened to a pick made while music plays.
package enum PickOutcome: Sendable, Equatable {
    /// The picked song started at once.
    case started
    /// The server is fetching the picked song; music keeps playing.
    case fetching
    /// The pick failed.
    case failed(PlaybackController.PlaybackFailure)
    /// A newer pick, play, stop or shutdown replaced this pick.
    case replaced
}

/// A song picked while another one plays, waiting to be fetched or failed.
public struct PendingPick: Sendable, Equatable {
    /// Where the pending pick stands.
    public enum State: Sendable, Equatable {
        /// The server is fetching the song.
        case waiting(Acquisition)
        /// Fetching the song failed.
        case failed(PlaybackController.PlaybackFailure)
    }

    /// The picked song's client id.
    public let songID: String
    /// The fetch state.
    public var state: State

    /// Creates a pending pick.
    ///
    /// - Parameters:
    ///   - songID: The picked song's client id.
    ///   - state: The fetch state.
    public init(songID: String, state: State) {
        self.songID = songID
        self.state = state
    }

    /// Whether the fetch failed.
    public var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }
}

/// Publishes the current song to the system's Now Playing surfaces.
@MainActor
public protocol SystemMediaPublishing: AnyObject {
    /// The handler for lock-screen and headphone commands.
    var commands: (any MediaCommandHandling)? { get set }
    /// Publishes a state, or nil to clear the Now Playing surfaces.
    func publish(_ state: NowPlayingState?)
}

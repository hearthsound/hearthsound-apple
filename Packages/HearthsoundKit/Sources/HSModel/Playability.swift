// SPDX-License-Identifier: MPL-2.0
// Playability: the one rule for whether a song can play now, shared by the phone and the car.
import Foundation

/// Whether a song can start playing now, decided from the phone's files and the connection.
///
/// A song with a file on the phone plays. Without the server only such a song does. With the
/// server a stored song plays, and a remote one when the account may ask the server to fetch it.
public struct PlayabilityRule: Sendable, Equatable {
    /// The ids of songs with a file on the phone.
    public let onDevice: Set<String>
    /// Whether the server can be reached.
    public let isReachable: Bool
    /// Whether the account may ask the server to fetch songs.
    public let canAcquire: Bool

    /// Creates the rule.
    ///
    /// - Parameters:
    ///   - onDevice: The ids of songs with a file on the phone.
    ///   - isReachable: Whether the server can be reached.
    ///   - canAcquire: Whether the account may ask the server to fetch songs.
    public init(onDevice: Set<String>, isReachable: Bool, canAcquire: Bool) {
        self.onDevice = onDevice
        self.isReachable = isReachable
        self.canAcquire = canAcquire
    }

    /// Whether the song can start playing now.
    ///
    /// - Parameter song: The song to test.
    /// - Returns: True when the song may start playing now.
    public func canPlay(_ song: Song) -> Bool {
        if onDevice.contains(song.id) { return true }
        guard isReachable else { return false }
        return song.availability.isStored || canAcquire
    }

    /// Whether a song has a file on the phone.
    ///
    /// - Parameter songID: The song's client id.
    /// - Returns: True when the phone holds a downloaded or kept copy.
    public func isOnPhone(_ songID: String) -> Bool {
        onDevice.contains(songID)
    }
}

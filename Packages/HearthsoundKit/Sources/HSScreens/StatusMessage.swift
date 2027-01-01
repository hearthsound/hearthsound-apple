// SPDX-License-Identifier: MPL-2.0
// StatusMessage: the platform-independent state text keys of the screens.
import Foundation
import HSModel
import HSPlayback

/// A state text as a value, mapped to localized text by the UI layer.
///
/// The enum carries no user-facing strings, so the screen models stay free of
/// localization and the UI layer owns every visible text.
package enum StatusMessage: Sendable, Equatable {
    /// Sources are being searched.
    case searchingSources
    /// A download is running, with an optional percent.
    case downloading(percent: Int?)
    /// The download is being verified or imported.
    case verifying
    /// Waiting for a download source to exist.
    case waitingForSource
    /// Waiting for the download source to answer.
    case waitingForSourceToAnswer
    /// The acquisition finished and the song or album is stored.
    case done
    /// The acquisition was cancelled.
    case cancelled
    /// A cancellation is being sent to the server.
    case cancelling
    /// The song could not be acquired, with an optional reason.
    case acquisitionFailed(reason: FailureReason?)
    /// The song could not be played.
    case playbackFailed
    /// The station could not serve more songs.
    case stationFailed
    /// The device has no network connection.
    case offline
    /// The server did not answer.
    case unreachable
    /// The server certificate is not trusted yet.
    case untrustedCertificate
    /// The server certificate's public key changed from the pin.
    case certificateChanged
    /// The local network permission was denied.
    case localNetworkDenied
    /// The username, password or API key was not accepted.
    case unauthorized
    /// The pasted API key was rejected.
    case apiKeyRejected
    /// Re-authentication used another account than the signed-in one.
    case differentUser(username: String)
    /// The API key could not be saved on the device.
    case keyNotSaved
    /// Too many attempts; retry after the given seconds when known.
    case rateLimited(after: TimeInterval?)
    /// The server is not a Hearthsound server.
    case notHearthsound
    /// The server version is below the oldest supported one.
    case serverTooOld(String)
    /// The server's native API version is newer than this app supports.
    case appTooOld
    /// The account may not do this, when the server names a reason.
    case forbidden(reason: String?)
    /// The server failed unexpectedly.
    case server
    /// The key could not be revoked; the user must remove it in the web client.
    case keyNotRevoked(keyName: String)
    /// A saved account could not be read to switch to it.
    case accountNotReadable

    /// Maps an acquisition to its progress or result text.
    ///
    /// - Parameter acquisition: The acquisition to describe.
    package init(acquisition: Acquisition) {
        if acquisition.state == .completed {
            self = .done
            return
        }
        if acquisition.state == .failed {
            self = .acquisitionFailed(reason: acquisition.failureReason)
            return
        }
        if acquisition.state == .cancelled {
            self = .cancelled
            return
        }
        if acquisition.awaitingSource {
            if acquisition.parkReason == .sourceUnavailable {
                self = .waitingForSourceToAnswer
            } else {
                self = .waitingForSource
            }
            return
        }
        switch acquisition.state {
        case .queued, .resolving, .searching:
            self = .searchingSources
        case .downloading:
            self = .downloading(percent: acquisition.percent)
        case .verifying, .importing:
            self = .verifying
        default:
            self = .searchingSources
        }
    }

    /// Maps a playback failure to its text.
    ///
    /// - Parameter failure: The failure to describe.
    package init(failure: PlaybackController.PlaybackFailure) {
        switch failure {
        case .acquisition(let reason, _):
            self = .acquisitionFailed(reason: reason)
        case .playback:
            self = .playbackFailed
        case .station:
            self = .stationFailed
        }
    }

    /// Maps an error to its text.
    ///
    /// - Parameter error: The error to describe.
    package init(error: HSError) {
        switch error {
        case .offline:
            self = .offline
        case .unreachable:
            self = .unreachable
        case .untrustedCertificate(_, let changed):
            self = changed ? .certificateChanged : .untrustedCertificate
        case .localNetworkDenied:
            self = .localNetworkDenied
        case .unauthorized:
            self = .unauthorized
        case .rateLimited(let after):
            self = .rateLimited(after: after)
        case .notHearthsound:
            self = .notHearthsound
        case .serverTooOld(let version):
            self = .serverTooOld(version)
        case .forbidden(let reason):
            self = .forbidden(reason: reason)
        case .notFound, .conflict, .invalid, .unavailable, .server, .decoding, .sourceReplaced, .cancelled:
            self = .server
        }
    }
}

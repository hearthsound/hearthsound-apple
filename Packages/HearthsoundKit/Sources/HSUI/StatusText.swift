// SPDX-License-Identifier: MPL-2.0
// StatusText: localized text for status, failure, playback and availability values.
import Foundation
import HSModel
import HSPlayback
import HSScreens

extension StatusMessage {
    /// The localized text shown for this status.
    var text: String {
        switch self {
        case .searchingSources:
            return String(localized: "Searching sources", bundle: #bundle)
        case .downloading(let percent):
            if let percent {
                return String(
                    format: String(localized: "Downloading %lld%%", bundle: #bundle),
                    Int64(percent)
                )
            }
            return String(localized: "Downloading", bundle: #bundle)
        case .verifying:
            return String(localized: "Verifying", bundle: #bundle)
        case .waitingForSource:
            return String(localized: "Waiting for a download source", bundle: #bundle)
        case .waitingForSourceToAnswer:
            return String(localized: "Waiting for the download source to answer", bundle: #bundle)
        case .done:
            return String(localized: "Done", bundle: #bundle)
        case .cancelled:
            return String(localized: "Cancelled", bundle: #bundle)
        case .cancelling:
            return String(localized: "Cancelling", bundle: #bundle)
        case .acquisitionFailed(let reason):
            if let reason {
                return String(
                    format: String(localized: "Could not get this song: %@.", bundle: #bundle),
                    reason.text
                )
            }
            return String(localized: "Could not get this song.", bundle: #bundle)
        case .playbackFailed:
            return String(localized: "Could not play this song.", bundle: #bundle)
        case .stationFailed:
            return String(localized: "Could not find more songs.", bundle: #bundle)
        case .offline:
            return String(localized: "You are offline", bundle: #bundle)
        case .unreachable:
            return String(localized: "No server answered at this address", bundle: #bundle)
        case .untrustedCertificate:
            return String(localized: "This server's certificate is not trusted.", bundle: #bundle)
        case .certificateChanged:
            return String(localized: "The server's certificate changed from the one you trusted.", bundle: #bundle)
        case .localNetworkDenied:
            return String(
                localized: "Local network access is denied. Allow Hearthsound in Settings to reach this server.",
                bundle: #bundle
            )
        case .unauthorized:
            return String(localized: "Wrong username or password.", bundle: #bundle)
        case .apiKeyRejected:
            return String(localized: "This API key is not valid.", bundle: #bundle)
        case .differentUser(let username):
            return String(
                format: String(localized: "Sign in as %@. To use another account, add it in Settings.", bundle: #bundle),
                username
            )
        case .accountNotReadable:
            return String(localized: "Could not read the saved account.", bundle: #bundle)
        case .keyNotSaved:
            return String(localized: "Could not save the key on this device. Try again.", bundle: #bundle)
        case .rateLimited(let after):
            if let after, after > 0 {
                return String(
                    format: String(localized: "Too many attempts. Try again in %lld seconds.", bundle: #bundle),
                    Int64(after.rounded(.up))
                )
            }
            return String(localized: "Too many attempts. Try again later.", bundle: #bundle)
        case .notHearthsound:
            return String(localized: "This is not a Hearthsound server", bundle: #bundle)
        case .serverTooOld(let version):
            return String(
                format: String(localized: "This server is too old (version %@).", bundle: #bundle),
                version
            )
        case .appTooOld:
            return String(localized: "This app is too old for this server. Update the app.", bundle: #bundle)
        case .forbidden(let reason):
            if let reason, !reason.isEmpty {
                return String(
                    format: String(localized: "The server refused the request: %@.", bundle: #bundle),
                    reason
                )
            }
            return String(localized: "The server refused the request.", bundle: #bundle)
        case .server:
            return String(localized: "The server ran into a problem.", bundle: #bundle)
        case .keyNotRevoked(let keyName):
            return String(
                format: String(localized: "The server did not answer. Remove the key \"%@\" in the web client.", bundle: #bundle),
                keyName
            )
        }
    }
}

/// The localized text for a failed account request, used by the password, credentials and services screens.
///
/// The server's own sentence is shown when it gives one for a refused change or conflict.
///
/// - Parameter error: The error the request returned.
/// - Returns: The message shown below the fields or the list.
func accountFailureText(_ error: HSError) -> String {
    switch error {
    case .invalid(let detail), .conflict(let detail):
        if let detail, !detail.isEmpty {
            return detail
        }
    case .offline:
        return String(localized: "You are offline", bundle: #bundle)
    case .rateLimited:
        return StatusMessage(error: error).text
    default:
        break
    }
    return String(localized: "The server did not answer. Try again in a moment.", bundle: #bundle)
}

/// The localized message for a failed service change.
///
/// - Parameter error: The error the change returned.
/// - Returns: The message shown below the fields or the list.
func serviceFailureText(_ error: HSError) -> String {
    switch error {
    case .server(status: 502), .server(status: 503), .unavailable:
        return String(localized: "The service did not answer. Try again in a moment.", bundle: #bundle)
    default:
        return accountFailureText(error)
    }
}

/// The localized message for a service that could not deliver plays.
///
/// - Parameters:
///   - problem: The delivery problem the server stored.
///   - service: The service's name.
///   - isWaiting: Whether plays wait for the server's next attempt.
/// - Returns: The sentence shown in the service's status section.
func deliveryProblemText(_ problem: DeliveryProblem, service: String, isWaiting: Bool) -> String {
    switch problem {
    case .notAnswering:
        if isWaiting {
            return String(
                format: String(
                    localized: "%@ did not answer when plays were sent. The server will try again.",
                    bundle: #bundle
                ),
                service
            )
        }
        return String(
            format: String(localized: "%@ did not answer when plays were sent.", bundle: #bundle),
            service
        )
    case .signInRefused:
        return String(
            format: String(
                localized: "%@ no longer accepts this account. Disconnect, then connect again.",
                bundle: #bundle
            ),
            service
        )
    case .notRecognized:
        return String(
            format: String(localized: "%@ did not recognize some of your plays.", bundle: #bundle),
            service
        )
    case .badSettings:
        return String(
            format: String(
                localized: "Some plays were not sent because the settings for %@ were not valid.",
                bundle: #bundle
            ),
            service
        )
    case .internalError:
        return String(
            format: String(localized: "Something went wrong while plays were sent to %@.", bundle: #bundle),
            service
        )
    case .other(let text):
        return String(
            format: String(localized: "%@ reported a problem: %@", bundle: #bundle),
            service,
            text
        )
    }
}

extension PasswordModel.FieldMessage {
    /// The localized message a password field shows.
    var text: String {
        switch self {
        case .currentEmpty:
            return String(localized: "Enter your current password.", bundle: #bundle)
        case .wrongPassword:
            return String(localized: "The current password is wrong.", bundle: #bundle)
        case .newEmpty:
            return String(localized: "Enter a new password.", bundle: #bundle)
        case .tooShort:
            return String(localized: "A password is at least 8 characters long.", bundle: #bundle)
        case .mismatch:
            return String(localized: "The passwords do not match.", bundle: #bundle)
        }
    }
}

/// The message shown under Play and Shuffle when starting playback failed.
///
/// - Parameter error: The error the play action returned, or nil on success.
/// - Returns: The message, or nil on success.
func playFailureText(_ error: HSError?) -> String? {
    guard let error else { return nil }
    if error == .notFound {
        return String(localized: "Nothing to play yet.", bundle: #bundle)
    }
    return String(localized: "Could not play this music.", bundle: #bundle)
}

/// The localized text for a failed station start.
///
/// - Parameter error: The error the start returned.
/// - Returns: The message shown next to the seed.
func stationFailureText(_ error: HSError) -> String {
    switch error {
    case .invalid:
        return String(localized: "No similar music was found.", bundle: #bundle)
    case .unavailable:
        return String(localized: "The music sources did not answer.", bundle: #bundle)
    case .offline:
        return String(localized: "You are offline", bundle: #bundle)
    case .unreachable:
        return String(localized: "The server did not answer.", bundle: #bundle)
    default:
        return String(localized: "Could not start this radio.", bundle: #bundle)
    }
}

@MainActor
extension SessionModel {
    /// The localized message of the last like, rating, library or station
    /// failure of an entity, when one failed.
    ///
    /// - Parameter id: The entity's client id.
    /// - Returns: The failure text, or nil when nothing failed.
    func failureText(for id: String) -> String? {
        if let failure = actions.failures[id] {
            return failure.message
        }
        if let error = stations.failures[id] {
            return stationFailureText(error)
        }
        return nil
    }

    /// The localized message a song's row shows in place of its second line, when the song's download, a like,
    /// a rating or its station failed.
    ///
    /// - Parameter id: The song's client id.
    /// - Returns: The failure text, or nil when nothing failed.
    func songFailureText(for id: String) -> String? {
        if case .failed(let failure)? = downloads.items[id]?.state {
            return failure.text
        }
        return failureText(for: id)
    }
}

/// Formats a number of seconds as whole minutes, at least one.
///
/// - Parameter seconds: The total playing time in seconds.
/// - Returns: The minute count, rounded up.
func minuteTotal(_ seconds: TimeInterval) -> Int {
    guard seconds.isFinite, seconds > 0 else { return 1 }
    return max(1, Int((seconds / 60).rounded(.up)))
}

extension LibraryActions.Failure {
    /// The localized message shown where the failed change was made.
    var message: String {
        switch self {
        case .like:
            return String(localized: "Could not save your like.", bundle: #bundle)
        case .rating:
            return String(localized: "Could not save your rating.", bundle: #bundle)
        case .library:
            return String(localized: "Could not change your library.", bundle: #bundle)
        }
    }
}

extension FailureReason {
    /// The localized explanation of this failure reason.
    var text: String {
        if self == .noCandidates {
            return String(localized: "no source has it", bundle: #bundle)
        }
        if self == .noAcceptableQuality {
            return String(localized: "no source meets the quality profile", bundle: #bundle)
        }
        if self == .allCandidatesFailed {
            return String(localized: "every source failed", bundle: #bundle)
        }
        if self == .verificationFailed {
            return String(localized: "the download did not match", bundle: #bundle)
        }
        if self == .backendUnavailable {
            return String(localized: "the download service is unreachable", bundle: #bundle)
        }
        if self == .quotaExceeded {
            return String(localized: "your daily quota is used up", bundle: #bundle)
        }
        if self == .permissionDenied {
            return String(localized: "you may not acquire songs", bundle: #bundle)
        }
        if self == .timeout {
            return String(localized: "it took too long", bundle: #bundle)
        }
        if self == .cancelled {
            return String(localized: "it was cancelled", bundle: #bundle)
        }
        return rawValue
    }
}

extension Availability {
    /// The words VoiceOver reads for this availability.
    var accessibilityText: String {
        if self == .local {
            return String(localized: "On server", bundle: #bundle)
        }
        if self == .cached {
            return String(localized: "Cached", bundle: #bundle)
        }
        if self == .acquiring {
            return String(localized: "Downloading", bundle: #bundle)
        }
        if self == .remote {
            return String(localized: "Not on server", bundle: #bundle)
        }
        if self == .unavailable {
            return String(localized: "Unavailable", bundle: #bundle)
        }
        return rawValue
    }
}

@MainActor
extension PlaybackController {
    /// The current song in the queue, when there is one.
    var currentQueueSong: Song? {
        queue.current
    }

    /// The localized status line for the current phase, or nil while playing,
    /// paused or idle.
    var statusText: String? {
        switch phase {
        case .idle, .playing, .paused:
            return nil
        case .resolving:
            return String(localized: "Loading", bundle: #bundle)
        case .waiting(let acquisition):
            return StatusMessage(acquisition: acquisition).text
        case .buffering:
            return String(localized: "Buffering", bundle: #bundle)
        case .recovering:
            return String(localized: "Reconnecting", bundle: #bundle)
        case .findingSongs:
            return String(localized: "Finding more songs", bundle: #bundle)
        case .failed(let failure):
            return StatusMessage(failure: failure).text
        }
    }

    /// The failure detail shown by the Details button, or nil unless failed.
    var failureDetailText: String? {
        guard case .failed(let failure) = phase else { return nil }
        let message = StatusMessage(failure: failure).text
        if case .acquisition(_, let detail) = failure, let detail, !detail.isEmpty {
            return message + "\n" + detail
        }
        return message
    }
}

/// Formats playback times as clock text.
enum TimeText {
    /// Formats a duration in seconds as `m:ss` or `h:mm:ss`.
    ///
    /// - Parameter seconds: The duration, or nil when unknown.
    /// - Returns: The clock text, or a placeholder when unknown.
    static func string(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else {
            return "--:--"
        }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

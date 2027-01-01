// SPDX-License-Identifier: MPL-2.0
// DownloadText: localized text for download failures and waits.
import Foundation
import HSModel

extension DownloadFailure {
    /// The localized line shown under a song whose download failed.
    var text: String {
        switch self {
        case .notOnServer:
            return String(localized: "Not on the server.", bundle: #bundle)
        case .damaged, .serverError:
            return String(localized: "Could not download this song.", bundle: #bundle)
        case .fetchFailed(let reason):
            let explanation = FailureReason(rawValue: reason).text
            return String(
                format: String(localized: "Could not get this song: %@.", bundle: #bundle),
                explanation
            )
        }
    }
}

extension DownloadWait {
    /// The localized line shown while a download waits.
    var text: String {
        switch self {
        case .wifi:
            return String(localized: "Waiting for Wi-Fi", bundle: #bundle)
        case .connection:
            return String(localized: "Waiting for a connection", bundle: #bundle)
        case .server:
            return String(localized: "Waiting for the server", bundle: #bundle)
        case .limit:
            return String(localized: "Download limit reached", bundle: #bundle)
        case .space:
            return String(localized: "Not enough space on this iPhone", bundle: #bundle)
        case .quota:
            return String(localized: "Daily quota used up", bundle: #bundle)
        }
    }
}

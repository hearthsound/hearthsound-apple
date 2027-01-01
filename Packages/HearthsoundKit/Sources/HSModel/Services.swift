// SPDX-License-Identifier: MPL-2.0
// Services: the connected services a server offers and their playlist schedules.
import Foundation

/// Why a service could not deliver the plays it was sent.
package enum DeliveryProblem: Equatable, Sendable {
    /// The service did not answer.
    case notAnswering
    /// The service no longer accepts the linked account.
    case signInRefused
    /// The service did not recognize the plays.
    case notRecognized
    /// The service's stored settings are not valid.
    case badSettings
    /// The service ran into a problem of its own.
    case internalError
    /// Any other text the server stored.
    case other(String)

    /// Reads the server's last error text as a delivery problem.
    ///
    /// - Parameter lastError: The stored last error text, when there is one.
    package init?(_ lastError: String?) {
        let text = lastError?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return nil }
        switch text.lowercased() {
        case "unavailable":
            self = .notAnswering
        case "unauthorized":
            self = .signInRefused
        case "not found":
            self = .notRecognized
        case "invalid configuration":
            self = .badSettings
        case "internal provider error":
            self = .internalError
        default:
            self = .other(text)
        }
    }
}

/// How often a linked service refreshes the playlists it generates.
package enum ScheduleFrequency: String, CaseIterable, Sendable {
    /// Every hour.
    case hourly
    /// Once a day.
    case daily
    /// Once a week, on Monday.
    case weekly
    /// Once a month, on the 1st.
    case monthly
    /// Once a year, on January 1.
    case yearly
}

/// When a linked service refreshes its generated playlists.
package struct PlaylistSchedule: Hashable, Sendable {
    /// The chosen frequency.
    package let frequency: ScheduleFrequency
    /// The hour of the day in the server's time zone; 4 for an hourly schedule.
    package let hour: Int
    /// The minute of the hour; 0 for an hourly schedule or an hour-precision service.
    package let minute: Int
    /// The frequencies the service allows, in the server's order.
    package let allowed: [ScheduleFrequency]
    /// Whether the listener picks the minute, or the server draws one within the hour.
    package let picksMinute: Bool

    /// Creates a schedule.
    ///
    /// - Parameters:
    ///   - frequency: The chosen frequency.
    ///   - hour: The hour of the day, 0 to 23.
    ///   - minute: The minute of the hour, 0 to 59.
    ///   - allowed: The frequencies the service allows.
    ///   - picksMinute: Whether the listener picks the minute.
    package init(
        frequency: ScheduleFrequency,
        hour: Int,
        minute: Int,
        allowed: [ScheduleFrequency],
        picksMinute: Bool
    ) {
        self.frequency = frequency
        self.hour = hour
        self.minute = minute
        self.allowed = allowed
        self.picksMinute = picksMinute
    }

    /// Reads a schedule from the `playlistSchedule` object the server sends.
    ///
    /// An hourly schedule carries no time, so it reads as 04:00, which is the time another frequency
    /// starts at. A frequency this app does not know makes the schedule unreadable.
    ///
    /// - Parameter json: The schedule object.
    package init?(json: JSONValue) {
        guard let frequency = json["frequency"]?.string.flatMap(ScheduleFrequency.init(rawValue:)) else {
            return nil
        }
        var hour = 4
        var minute = 0
        if let time = json["time"]?.string {
            let parts = time.split(separator: ":").compactMap { Int($0) }
            if parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) {
                hour = parts[0]
                minute = parts[1]
            }
        }
        let allowed = (json["allowedFrequencies"]?.array ?? [])
            .compactMap(\.string)
            .compactMap(ScheduleFrequency.init(rawValue:))
        let precision = json["timePrecision"]?.string
        self.init(
            frequency: frequency,
            hour: hour,
            minute: minute,
            allowed: allowed,
            picksMinute: precision == "minute"
        )
    }

    /// The time sent with a schedule: nil for an hourly one, which the server ignores, else `HH:MM`.
    ///
    /// - Parameters:
    ///   - frequency: The chosen frequency.
    ///   - hour: The hour of the day, 0 to 23.
    ///   - minute: The minute of the hour, 0 to 59.
    /// - Returns: The time text, or nil for hourly.
    package static func timeText(frequency: ScheduleFrequency, hour: Int, minute: Int) -> String? {
        guard frequency != .hourly else { return nil }
        let boundedHour = min(max(hour, 0), 23)
        let boundedMinute = min(max(minute, 0), 59)
        return String(format: "%02d:%02d", boundedHour, boundedMinute)
    }
}

/// One service a server offers, such as a scrobbler, with what the account stored for it.
package struct ConnectedService: Hashable, Sendable, Identifiable {
    /// The service's instance slug, which every request names it by.
    package let slug: String
    /// The name the server shows for the service.
    package let name: String
    /// What the service takes part in: `scrobble` and `discovery`.
    package let layers: [String]
    /// Whether the account links in the browser, in the web client.
    package let linksInBrowser: Bool
    /// The form that links the account, or nil when it links in the browser or the form is unusable.
    package let form: ServiceForm?
    /// Whether the account has linked the service.
    package let isLinked: Bool
    /// The name of the linked account, when there is one.
    package let accountName: String?
    /// The stored configuration, with `[sealed]` in place of every write-only value.
    package let config: [String: JSONValue]
    /// How many plays wait to be delivered.
    package let waitingPlays: Int
    /// How many plays could not be delivered.
    package let failedPlays: Int
    /// The most recent delivery failure, when there is one.
    package let lastError: String?
    /// When the service refreshes its generated playlists, when it makes any.
    package let schedule: PlaylistSchedule?

    /// The service's identity for lists.
    package var id: String {
        slug
    }

    /// Creates a service.
    ///
    /// - Parameters:
    ///   - slug: The instance slug.
    ///   - name: The displayed name.
    ///   - layers: The layers the service takes part in.
    ///   - linksInBrowser: Whether the account links in the web client.
    ///   - form: The linking form, when the service shows one.
    ///   - isLinked: Whether the account linked the service.
    ///   - accountName: The linked account's name, when there is one.
    ///   - config: The stored configuration.
    ///   - waitingPlays: How many plays wait to be delivered.
    ///   - failedPlays: How many plays could not be delivered.
    ///   - lastError: The most recent delivery failure, when there is one.
    ///   - schedule: The playlist schedule, when the service makes playlists.
    package init(
        slug: String,
        name: String,
        layers: [String],
        linksInBrowser: Bool,
        form: ServiceForm?,
        isLinked: Bool,
        accountName: String? = nil,
        config: [String: JSONValue] = [:],
        waitingPlays: Int = 0,
        failedPlays: Int = 0,
        lastError: String? = nil,
        schedule: PlaylistSchedule? = nil
    ) {
        self.slug = slug
        self.name = name
        self.layers = layers
        self.linksInBrowser = linksInBrowser
        self.form = form
        self.isLinked = isLinked
        self.accountName = accountName
        self.config = config
        self.waitingPlays = waitingPlays
        self.failedPlays = failedPlays
        self.lastError = lastError
        self.schedule = schedule
    }
}

extension ConnectedService {
    /// Whether the service reports plays, so the list says "Scrobbling".
    package var isScrobbler: Bool {
        layers.contains("scrobble")
    }

    /// Whether the service recommends music, so the list says "Recommendations".
    package var isDiscovery: Bool {
        layers.contains("discovery")
    }

    /// The same service with another playlist schedule.
    ///
    /// - Parameter schedule: The schedule to show, or nil to drop it.
    /// - Returns: A copy of the service.
    package func withSchedule(_ schedule: PlaylistSchedule?) -> ConnectedService {
        ConnectedService(
            slug: slug,
            name: name,
            layers: layers,
            linksInBrowser: linksInBrowser,
            form: form,
            isLinked: isLinked,
            accountName: accountName,
            config: config,
            waitingPlays: waitingPlays,
            failedPlays: failedPlays,
            lastError: lastError,
            schedule: schedule
        )
    }

    /// The service after the account unlinked it: no account, no configuration and no schedule.
    package var unlinked: ConnectedService {
        ConnectedService(
            slug: slug,
            name: name,
            layers: layers,
            linksInBrowser: linksInBrowser,
            form: form,
            isLinked: false
        )
    }
}

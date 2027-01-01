// SPDX-License-Identifier: MPL-2.0
// ServicesModel: the connected services, saving a configuration, disconnecting and the playlist schedule.
import Foundation
import HSModel
import HSNativeAPI
import HSTransport
import Observation

/// The services the server offers, what the account stored for them and their playlist schedules.
///
/// Owned by the session, so a schedule write that still waits goes out when the session closes.
@MainActor
@Observable
package final class ServicesModel {
    /// What the list is doing.
    package enum Phase: Equatable, Sendable {
        /// Reading the list for the first time.
        case loading
        /// The list was read; it may be empty.
        case loaded
        /// Reading the list failed and nothing is shown yet.
        case failed(HSError)
    }

    /// How long a schedule change waits for another before it is sent, in seconds.
    package static let scheduleDelay: TimeInterval = 0.6
    /// How long a waiting schedule may take when the session closes, in seconds.
    package static let closeTimeout: TimeInterval = 5

    /// The list's phase.
    package private(set) var phase: Phase = .loading
    /// The services, in the server's order.
    package private(set) var services: [ConnectedService] = []
    /// Why the last reload failed, shown below the list.
    package private(set) var loadFailure: HSError?
    /// Why the last schedule change of a service failed, keyed by slug.
    package private(set) var scheduleFailures: [String: HSError] = [:]
    /// Called when the server refuses the key.
    package var onUnauthorized: (() -> Void)?

    private var native: NativeAPI
    private let clock: any HSTiming
    /// The last schedule each service's server confirmed, to go back to when a change is refused.
    private var confirmed: [String: PlaylistSchedule] = [:]
    /// The schedule a listener picked that the server has not confirmed yet.
    private var pending: [String: PlaylistSchedule] = [:]
    /// A token per service, raised on every schedule change and schedule answer, so a newer change wins.
    private var scheduleTokens: [String: Int] = [:]
    /// The delayed send of a schedule per service.
    private var scheduleTasks: [String: Task<Void, Never>] = [:]
    /// Counts the loads started, so a late answer of an older load changes nothing.
    private var loadCount = 0
    /// A counter per service, raised when a save, disconnect or confirmed schedule changed it, so a
    /// list answer read before the change does not put the old state back.
    private var versions: [String: Int] = [:]

    /// Creates the model for one session connection.
    ///
    /// - Parameters:
    ///   - native: The native API client of the connection.
    ///   - clock: The timing clock the schedule delay waits on.
    package init(native: NativeAPI, clock: any HSTiming) {
        self.native = native
        self.clock = clock
    }

    /// Replaces the API client after the connection changes.
    ///
    /// - Parameter native: The client for the new connection.
    package func update(native: NativeAPI) {
        self.native = native
    }

    /// Reads the services from the server.
    ///
    /// A failed reload keeps the list that is shown. A schedule chosen while the read ran is kept.
    package func load() async {
        loadCount += 1
        let sequence = loadCount
        let seen = versions
        do {
            let loaded = try await native.services()
            guard sequence == loadCount else { return }
            var updated: [ConnectedService] = []
            for service in loaded {
                if versions[service.slug] != seen[service.slug],
                   let current = services.first(where: { $0.slug == service.slug }) {
                    updated.append(current)
                } else if let chosen = pending[service.slug] {
                    updated.append(service.withSchedule(chosen))
                } else {
                    updated.append(service)
                    if let schedule = service.schedule {
                        confirmed[service.slug] = schedule
                    }
                }
            }
            services = updated
            phase = .loaded
            loadFailure = nil
            let present = Set(loaded.map(\.slug))
            confirmed = confirmed.filter { present.contains($0.key) }
        } catch let error as HSError {
            guard sequence == loadCount, error != .cancelled else { return }
            fail(error)
        } catch {
            guard sequence == loadCount else { return }
            fail(.unreachable)
        }
    }

    /// Saves a service's configuration and applies the server's answer.
    ///
    /// The answer replaces the service but keeps a schedule the listener changed while it was on its way.
    ///
    /// - Parameters:
    ///   - slug: The service's instance slug.
    ///   - config: The whole configuration to send, with `[sealed]` for every secret not retyped.
    /// - Returns: The stored service, or why saving failed.
    package func save(
        slug: String,
        config: [String: JSONValue]
    ) async -> Result<ConnectedService, HSError> {
        let token = scheduleTokens[slug] ?? 0
        do {
            let saved = try await native.saveService(slug: slug, config: config)
            guard let index = services.firstIndex(where: { $0.slug == slug }) else {
                return .success(saved)
            }
            // A schedule the listener chose and has not seen confirmed yet wins over the answer's.
            if let chosen = pending[slug] {
                services[index] = saved.withSchedule(chosen)
            } else if (scheduleTokens[slug] ?? 0) != token, let shown = services[index].schedule {
                services[index] = saved.withSchedule(shown)
            } else {
                services[index] = saved
                if let schedule = saved.schedule {
                    confirmed[slug] = schedule
                }
                scheduleFailures[slug] = nil
            }
            versions[slug, default: 0] += 1
            return .success(saved)
        } catch let error as HSError {
            if error == .unauthorized {
                onUnauthorized?()
            }
            return .failure(error)
        } catch {
            return .failure(.unreachable)
        }
    }

    /// Shows a new playlist schedule at once and sends it once the listener stops changing it.
    ///
    /// The change goes out `scheduleDelay` seconds after the last one. A refusal puts the confirmed
    /// schedule back and records the error; a newer change wins over an older answer.
    ///
    /// - Parameters:
    ///   - slug: The service's instance slug.
    ///   - frequency: The chosen frequency.
    ///   - hour: The hour of the day in the server's time zone, 0 to 23.
    ///   - minute: The minute of the hour, 0 to 59.
    package func setSchedule(slug: String, frequency: ScheduleFrequency, hour: Int, minute: Int) {
        guard let index = services.firstIndex(where: { $0.slug == slug }),
              let current = services[index].schedule
        else {
            return
        }
        let chosen = PlaylistSchedule(
            frequency: frequency,
            hour: hour,
            minute: minute,
            allowed: current.allowed,
            picksMinute: current.picksMinute
        )
        guard chosen != current else { return }
        if confirmed[slug] == nil, pending[slug] == nil {
            confirmed[slug] = current
        }
        pending[slug] = chosen
        scheduleTokens[slug, default: 0] += 1
        let token = scheduleTokens[slug, default: 0]
        scheduleFailures[slug] = nil
        services[index] = services[index].withSchedule(chosen)
        scheduleTasks[slug]?.cancel()
        let clock = self.clock
        scheduleTasks[slug] = Task { [weak self] in
            do {
                try await clock.sleep(for: Self.scheduleDelay)
            } catch {
                return
            }
            await self?.sendSchedule(slug: slug, token: token)
        }
    }

    /// Why the last schedule change of a service failed, when one did.
    ///
    /// - Parameter slug: The service's instance slug.
    /// - Returns: The error, or nil when the last change went through.
    package func scheduleFailure(slug: String) -> HSError? {
        scheduleFailures[slug]
    }

    /// Disconnects a service, dropping its waiting schedule first.
    ///
    /// A service the server no longer has linked counts as disconnected.
    ///
    /// - Parameter slug: The service's instance slug.
    /// - Returns: Why disconnecting failed, or nil when the service is unlinked.
    package func disconnect(slug: String) async -> HSError? {
        dropSchedule(slug: slug)
        do {
            try await native.disconnectService(slug: slug)
        } catch let error as HSError {
            guard error == .notFound else {
                if error == .unauthorized {
                    onUnauthorized?()
                }
                if let previous = confirmed[slug],
                   let index = services.firstIndex(where: { $0.slug == slug }) {
                    services[index] = services[index].withSchedule(previous)
                }
                return error
            }
        } catch {
            if let previous = confirmed[slug], let index = services.firstIndex(where: { $0.slug == slug }) {
                services[index] = services[index].withSchedule(previous)
            }
            return .unreachable
        }
        if let index = services.firstIndex(where: { $0.slug == slug }) {
            services[index] = services[index].unlinked
        }
        confirmed[slug] = nil
        pending[slug] = nil
        scheduleFailures[slug] = nil
        scheduleTokens[slug, default: 0] += 1
        versions[slug, default: 0] += 1
        return nil
    }

    /// Forgets why the last schedule change of a service failed, when its page closes.
    ///
    /// - Parameter slug: The service's instance slug.
    package func clearScheduleFailure(slug: String) {
        scheduleFailures[slug] = nil
    }

    /// Sends a waiting schedule now, waiting at most `closeTimeout` seconds.
    ///
    /// Called when the session closes or signs out, before its connection ends.
    package func close() async {
        let waiting = scheduleTasks.keys.filter { pending[$0] != nil }
        for slug in scheduleTasks.keys {
            scheduleTasks[slug]?.cancel()
        }
        scheduleTasks.removeAll()
        guard !waiting.isEmpty else { return }
        let clock = self.clock
        let sends = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for slug in waiting {
                    group.addTask { [weak self] in
                        await self?.sendPendingSchedule(slug: slug)
                    }
                }
            }
        }
        let timeout = Task {
            try? await clock.sleep(for: Self.closeTimeout)
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await sends.value
            }
            group.addTask {
                await timeout.value
            }
            await group.next()
            timeout.cancel()
            sends.cancel()
        }
    }

    /// Stops for sign-out: cancels waiting schedule writes and drops their edits.
    package func stop() {
        for slug in scheduleTasks.keys {
            scheduleTasks[slug]?.cancel()
        }
        scheduleTasks.removeAll()
        pending.removeAll()
        for slug in scheduleTokens.keys {
            scheduleTokens[slug, default: 0] += 1
        }
        scheduleFailures.removeAll()
        onUnauthorized = nil
    }

    /// Sends the schedule a listener picked, when it is still the one shown.
    ///
    /// - Parameters:
    ///   - slug: The service's instance slug.
    ///   - token: The schedule token captured when the change was made.
    private func sendSchedule(slug: String, token: Int) async {
        guard scheduleTokens[slug] == token, let chosen = pending[slug] else { return }
        do {
            let saved = try await native.saveSchedule(
                slug: slug,
                frequency: chosen.frequency,
                hour: chosen.hour,
                minute: chosen.minute
            )
            guard scheduleTokens[slug] == token else {
                // A newer change owns the screen; an accepted older one still tells what the server has.
                if pending[slug] == nil, let schedule = saved.schedule {
                    confirmed[slug] = schedule
                }
                return
            }
            pending[slug] = nil
            if let schedule = saved.schedule {
                confirmed[slug] = schedule
            }
            scheduleFailures[slug] = nil
            if let index = services.firstIndex(where: { $0.slug == slug }) {
                services[index] = saved
            }
            versions[slug, default: 0] += 1
        } catch let error as HSError {
            guard scheduleTokens[slug] == token, error != .cancelled else { return }
            refused(slug: slug, error: error)
        } catch is CancellationError {
            return
        } catch {
            guard scheduleTokens[slug] == token else { return }
            refused(slug: slug, error: .unreachable)
        }
    }

    /// Sends the pending schedule of a service right away.
    ///
    /// - Parameter slug: The service's instance slug.
    private func sendPendingSchedule(slug: String) async {
        await sendSchedule(slug: slug, token: scheduleTokens[slug] ?? 0)
    }

    /// Puts the confirmed schedule back after a refusal and records the error.
    ///
    /// - Parameters:
    ///   - slug: The service's instance slug.
    ///   - error: Why the change was refused.
    private func refused(slug: String, error: HSError) {
        pending[slug] = nil
        if let previous = confirmed[slug], let index = services.firstIndex(where: { $0.slug == slug }) {
            services[index] = services[index].withSchedule(previous)
        }
        scheduleFailures[slug] = error
        if error == .unauthorized {
            onUnauthorized?()
        }
    }

    /// Drops a waiting schedule write of a service.
    ///
    /// - Parameter slug: The service's instance slug.
    private func dropSchedule(slug: String) {
        scheduleTasks[slug]?.cancel()
        scheduleTasks[slug] = nil
        pending[slug] = nil
        scheduleTokens[slug, default: 0] += 1
    }

    /// Applies a failed load: Sign In opens on a refused key, and the list stays when it was shown.
    ///
    /// - Parameter error: Why the request failed.
    private func fail(_ error: HSError) {
        if error == .unauthorized {
            onUnauthorized?()
        }
        loadFailure = error
        phase = services.isEmpty ? .failed(error) : .loaded
    }
}

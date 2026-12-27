// SPDX-License-Identifier: MPL-2.0
// SystemAudioSession: the AVAudioSession-backed audio session controller.
#if os(iOS)
import AVFoundation
import Foundation
import HSPlayback

/// Controls the app's `AVAudioSession` and reports interruptions, resumption
/// recommendations and output route loss as session events.
@MainActor
public final class SystemAudioSession: AudioSessionControlling {
    private let relay = EventRelay<AudioSessionEvent>()
    private let session: AVAudioSession
    private var observers: [NotificationCenter.ObservationToken] = []
    private var routeObserver: NSObjectProtocol?
    private var mediaServicesObserver: NSObjectProtocol?

    /// Creates the controller and starts observing `AVAudioSession` notifications.
    public init() {
        self.session = AVAudioSession.sharedInstance()
        let center = NotificationCenter.default
        observers.append(center.addObserver(of: AVAudioSession.self, for: .didBecomeInactive) { [weak self] message in
            self?.handleDeactivation(message.deactivationResult)
        })
        observers.append(center.addObserver(of: AVAudioSession.self, for: .resumptionRecommendation) { [weak self] message in
            self?.handleResumption(message.recommendation)
        })
        routeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let raw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            Task { @MainActor [weak self] in
                guard let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
                self?.handleRouteChange(reason)
            }
        }
        mediaServicesObserver = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.relay.yield(.servicesReset)
            }
        }
    }

    /// Returns a fresh event stream for the caller.
    public func events() -> AsyncStream<AudioSessionEvent> {
        relay.stream()
    }

    /// Configures the long-form playback category and activates the session.
    ///
    /// - Throws: The `AVAudioSession` error when the category cannot be set or the session cannot be activated.
    public func activate() async throws {
        try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
        try session.setActive(true)
    }

    /// Deactivates the session and lets other audio apps resume.
    public func deactivate() {
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Reports system interruptions and ignores app-requested deactivations.
    private func handleDeactivation(_ result: AVAudioSession.DeactivationResult) {
        switch result {
        case .systemInterruption:
            relay.yield(.interrupted)
        case .appDeactivated:
            break
        @unknown default:
            break
        }
    }

    /// Reports the system's resumption recommendation.
    private func handleResumption(_ recommendation: AVAudioSession.ResumptionRecommendation) {
        switch recommendation {
        case .shouldResume:
            relay.yield(.resumeRecommended(true))
        case .shouldNotResume:
            relay.yield(.resumeRecommended(false))
        @unknown default:
            break
        }
    }

    /// Reports the loss of the current output route.
    private func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason) {
        if reason == .oldDeviceUnavailable {
            relay.yield(.outputLost)
        }
    }
}
#endif

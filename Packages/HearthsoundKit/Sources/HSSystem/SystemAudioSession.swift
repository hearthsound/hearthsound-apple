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
    /// The session's event stream.
    public let events: AsyncStream<AudioSessionEvent>

    private let continuation: AsyncStream<AudioSessionEvent>.Continuation
    private let session: AVAudioSession
    private var observers: [NotificationCenter.ObservationToken] = []
    private var routeObserver: NSObjectProtocol?

    /// Creates the controller and starts observing `AVAudioSession` notifications.
    public init() {
        let (stream, continuation) = AsyncStream<AudioSessionEvent>.makeStream()
        events = stream
        self.continuation = continuation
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
            continuation.yield(.interrupted)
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
            continuation.yield(.resumeRecommended(true))
        case .shouldNotResume:
            continuation.yield(.resumeRecommended(false))
        @unknown default:
            break
        }
    }

    /// Reports the loss of the current output route.
    private func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason) {
        if reason == .oldDeviceUnavailable {
            continuation.yield(.outputLost)
        }
    }
}
#endif

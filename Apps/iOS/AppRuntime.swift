// SPDX-License-Identifier: MPL-2.0
// AppRuntime: builds the app's system services, dependencies and app model.
import BackgroundTasks
import Foundation
import HSAudioEngine
import HSModel
import HSScreens
import HSStore
import HSSystem
import UIKit

/// The app's runtime: one shared instance that builds the system services,
/// the injected dependencies and the app model.
@MainActor
final class AppRuntime {
    /// The shared runtime.
    static let shared = AppRuntime()

    /// The injected dependencies.
    let dependencies: AppDependencies
    /// The app model.
    let model: AppModel

    private let networkMonitor: NetworkMonitor

    /// Builds the services, dependencies and model.
    private init() {
        let fileManager = FileManager.default
        let baseSupport = (try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let baseCaches = (try? fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let supportDirectory = baseSupport.appendingPathComponent("Hearthsound", isDirectory: true)
        let cachesDirectory = baseCaches.appendingPathComponent("Hearthsound", isDirectory: true)
        try? fileManager.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: cachesDirectory, withIntermediateDirectories: true)

        let monitor = NetworkMonitor()
        self.networkMonitor = monitor
        let localNetwork = LocalNetworkCheck(
            resignedActive: UIApplication.willResignActiveNotification,
            becameActive: UIApplication.didBecomeActiveNotification
        )
        let keyName = UIDevice.current.userInterfaceIdiom == .pad
            ? "Hearthsound on iPad"
            : "Hearthsound on iPhone"
        let dependencies = AppDependencies(
            engine: SampleBufferEngine(),
            session: SystemAudioSession(),
            media: NowPlayingPublisher(),
            secrets: KeychainStore(),
            supportDirectory: supportDirectory,
            cachesDirectory: cachesDirectory,
            keyName: keyName,
            localNetworkAccess: { await localNetwork.access(to: $0) },
            networkChanges: monitor.changes,
            scheduleRefresh: {
                let request = BGAppRefreshTaskRequest(identifier: AppModel.refreshTaskIdentifier)
                request.earliestBeginDate = Date(timeIntervalSinceNow: 3600)
                try? BGTaskScheduler.shared.submit(request)
            }
        )
        self.dependencies = dependencies
        self.model = AppModel(dependencies: dependencies)
    }
}

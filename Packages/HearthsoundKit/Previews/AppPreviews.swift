// SPDX-License-Identifier: MPL-2.0
// AppPreviews: the signed-in shell with the mini player, the update notice and the app's launch states.
import Foundation
import HSModel
import HSPlayback
import HSScreens
import HSStore
import HSTestSupport
import SwiftUI
@testable import HSUI

/// The states of the signed-in shell.
enum AppScene: String, PreviewScene {
    /// The shell with an empty queue.
    case nothingPlaying = "Nothing Playing"
    /// The shell playing a stored song, with the mini player above the tabs.
    case miniPlayer = "Mini Player"
    /// A remote song that the server is fetching, with the mini player's progress line.
    case miniPlayerFetching = "Mini Player Fetching"
    /// The server speaks a newer API than this app, so the update notice replaces the tabs.
    case updateRequired = "Update Required"

    /// How the server behaves.
    var server: PreviewServer {
        switch self {
        case .nothingPlaying, .miniPlayer:
            return .sample
        case .miniPlayerFetching:
            return .answering(SampleServer.remoteAnswer(SampleServer.downloadingAcquisition))
        case .updateRequired:
            return .answering { request in
                if request.path == "/api/v1/system/info" {
                    return SampleServer.json(SampleServer.systemInfoJSON(apiVersion: 2))
                }
                return SampleServer.answer(request)
            }
        }
    }

    /// Whether the session refreshes itself as after a real sign-in.
    var starts: Bool {
        self == .updateRequired
    }

    /// Starts playback once the content is stored.
    var prepare: @MainActor (SessionModel, FakeEngine) async -> Void {
        switch self {
        case .miniPlayer:
            return { session, engine in
                await SamplePlayback.startPlaying(session, engine, songs: [Samples.song(1)], at: 62)
            }
        case .miniPlayerFetching:
            return { session, _ in
                session.playback.play([SampleServer.remoteSong], startingAt: 0)
                await SamplePlayback.waitUntil {
                    if case .waiting = session.playback.phase { return true }
                    return false
                }
            }
        case .nothingPlaying, .updateRequired:
            return { _, _ in }
        }
    }
}

#Preview("App", arguments: AppScene.allCases) { scene in
    PreviewSession(chrome: .none, server: scene.server, starts: scene.starts, prepare: scene.prepare) { session in
        SignedInView(session: session)
    }
}

/// The states of the app before a session starts.
enum LaunchScene: String, PreviewScene {
    /// The app is reading its stored account.
    case launching = "Launching"
    /// A stored account exists but its key cannot be read.
    case couldNotReadAccount = "Could Not Read Account"
}

/// A key store that throws when a key is read, for the unreadable-account state.
private struct ThrowingSecretStore: SecretStore {
    /// The read failure.
    private struct Failure: Error {}
    /// Throws on every read.
    func secret(for accountID: String) throws -> String? {
        throw Failure()
    }
    /// Does nothing.
    func setSecret(_ secret: String, for accountID: String) throws {}
    /// Does nothing.
    func removeSecret(for accountID: String) throws {}
}

#Preview("Launch", arguments: LaunchScene.allCases) { scene in
    PreviewHost(chrome: .none, server: .silent, prepare: { world in
        switch scene {
        case .launching:
            return AppModel(dependencies: world.dependencies())
        case .couldNotReadAccount:
            let account = Account(
                id: "preview",
                address: URL(string: "https://music.example.com")!,
                userID: "us_1",
                username: "sam",
                displayName: "Sam",
                keyID: nil,
                isAdmin: true,
                canAcquire: true,
                canDownload: true,
                canUpload: true,
                pinnedKeySHA256: nil,
                serverVersion: .minimum
            )
            _ = try? await world.accountStore.save(account)
            let model = AppModel(dependencies: world.dependencies(secrets: ThrowingSecretStore()))
            model.start()
            await SamplePlayback.waitUntil {
                if case .failed = model.state { return true }
                return false
            }
            return model
        }
    }) { model in
        AppView(model: model)
    }
}

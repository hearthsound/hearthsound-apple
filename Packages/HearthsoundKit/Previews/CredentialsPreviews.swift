// SPDX-License-Identifier: MPL-2.0
// CredentialsPreviews: the API keys and app passwords pages and the create sheet in each state.
import Foundation
import HSModel
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// The states of the API Keys and App Passwords lists.
enum CredentialsScene: String, PreviewScene {
    /// Reading the list for the first time.
    case loading = "Loading"
    /// The account has no credential of this kind.
    case empty = "Empty"
    /// The list with this device's own key and a name of 64 characters.
    case filled = "Filled"
    /// Revoking failed and the text sits below the list.
    case revokeFailed = "Revoke Failed"
    /// Reading the list failed and nothing is shown.
    case failed = "Failed"

    /// The list's phase.
    var phase: CredentialsModel.Phase {
        switch self {
        case .loading:
            return .loading
        case .failed:
            return .failed(.server(status: 500))
        case .empty, .filled, .revokeFailed:
            return .loaded
        }
    }

    /// The credentials to list.
    var credentials: [Credential] {
        guard self == .filled || self == .revokeFailed else { return [] }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        return [
            Credential(
                id: "ak_own",
                name: "Hearthsound on iPhone",
                prefix: "hs_k7m2p9xd",
                createdAt: now.addingTimeInterval(-86_400 * 12),
                lastUsedAt: now.addingTimeInterval(-120)
            ),
            Credential(
                id: "ak_long",
                name: String(String(repeating: "Practice room laptop ", count: 4).prefix(64)),
                prefix: "hs_p3x9v2ta",
                createdAt: now.addingTimeInterval(-86_400 * 40)
            ),
            Credential(
                id: "ak_script",
                name: "Playlist backup script",
                prefix: "hs_t8n4w6jb",
                createdAt: now.addingTimeInterval(-86_400 * 3),
                lastUsedAt: now.addingTimeInterval(-86_400)
            ),
        ]
    }

    /// Why the text below the list shows, when it does.
    var failure: HSError? {
        self == .revokeFailed ? .server(status: 500) : nil
    }
}

#Preview("API Keys", arguments: CredentialsScene.allCases) { scene in
    NavigationStack {
        CredentialsView(
            kind: .apiKey,
            phase: scene.phase,
            credentials: scene.credentials,
            failure: scene.failure,
            isOwn: { $0.id == "ak_own" },
            onRefresh: {},
            onRevoke: { _ in },
            onAdd: {}
        )
    }
    .appStyle()
}

#Preview("App Passwords", arguments: CredentialsScene.allCases) { scene in
    NavigationStack {
        CredentialsView(
            kind: .appPassword,
            phase: scene.phase,
            credentials: scene.credentials.map { credential in
                Credential(
                    id: credential.id.replacingOccurrences(of: "ak_", with: "ap_"),
                    name: credential.name,
                    createdAt: credential.createdAt,
                    lastUsedAt: credential.lastUsedAt
                )
            },
            failure: scene.failure,
            isOwn: { _ in false },
            onRefresh: {},
            onRevoke: { _ in },
            onAdd: {}
        )
    }
    .appStyle()
}

/// The states of the create sheet.
enum CredentialSheetScene: String, PreviewScene {
    /// The empty name field.
    case naming = "Naming"
    /// The credential is being created.
    case creating = "Creating"
    /// An API key was created and its secret is shown.
    case createdKey = "Created Key"
    /// An app password was created, with the server and username to enter with it.
    case createdPassword = "Created App Password"
    /// Creating failed and the name stays.
    case failed = "Failed"

    /// Which kind of credential the sheet creates.
    var kind: CredentialKind {
        self == .createdPassword ? .appPassword : .apiKey
    }

    /// The secret the created scenes show.
    var secret: String {
        kind == .apiKey
            ? "hs_k7m2p9xd4tq8w3n6y2r5vb1cz0f7j8s9a6d3e5g"
            : "fcmengy08whgvssp4qhc"
    }
}

#Preview("Credentials Sheet", arguments: CredentialSheetScene.allCases) { scene in
    PreviewHost(chrome: .none, prepare: { _ in
        await scene.makeModel()
    }) { model in
        CreateCredentialSheet(
            kind: scene.kind,
            serverAddress: "http://192.168.1.5:4399",
            username: "sam",
            model: model,
            onDone: {}
        )
    }
}

extension CredentialSheetScene {
    /// Builds the form in the state the scene shows.
    ///
    /// - Returns: The form.
    @MainActor
    func makeModel() async -> CredentialFormModel {
        switch self {
        case .naming:
            return CredentialFormModel { _ in .failure(.cancelled) }
        case .creating:
            let model = CredentialFormModel { _ in
                try? await Task.sleep(for: .seconds(3600))
                return .failure(.cancelled)
            }
            model.name = "Studio laptop"
            model.submit()
            await SamplePlayback.waitUntil { model.phase == .creating }
            return model
        case .createdKey, .createdPassword:
            let secret = self.secret
            let kind = self.kind
            let model = CredentialFormModel { name in
                .success(CreatedCredential(
                    credential: Credential(
                        id: kind == .apiKey ? "ak_new" : "ap_new",
                        name: name,
                        prefix: kind == .apiKey ? "hs_k7m2p9xd" : nil,
                        createdAt: Date(timeIntervalSince1970: 1_800_000_000)
                    ),
                    secret: secret
                ))
            }
            model.name = kind == .apiKey ? "Studio laptop" : "Phone player"
            model.submit()
            await SamplePlayback.waitUntil { model.isCreated }
            return model
        case .failed:
            let model = CredentialFormModel { _ in .failure(.server(status: 500)) }
            model.name = "Studio laptop"
            model.submit()
            await SamplePlayback.waitUntil {
                if case .failed = model.phase { return true }
                return false
            }
            return model
        }
    }
}

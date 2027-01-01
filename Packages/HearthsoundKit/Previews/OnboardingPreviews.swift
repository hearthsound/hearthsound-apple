// SPDX-License-Identifier: MPL-2.0
// OnboardingPreviews: connecting to a server, the certificate sheet and signing in, in each of their states.
import Foundation
import HSModel
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// The states of the connect screen.
enum ConnectScene: String, PreviewScene {
    /// The empty form.
    case empty = "Empty"
    /// The form with a notice above the address field.
    case notice = "Notice"
    /// A probe that has not answered yet.
    case connecting = "Connecting"
    /// A probe that failed because nothing answered.
    case noAnswer = "No Answer"
    /// A probe that failed because the local network permission was denied.
    case localNetworkDenied = "Local Network Denied"
    /// A server that still needs its first administrator.
    case needsSetup = "Needs Setup"

    /// How the server behaves.
    var server: PreviewServer {
        switch self {
        case .empty, .notice, .connecting:
            return .silent
        case .noAnswer, .localNetworkDenied:
            return .unreachable
        case .needsSetup:
            return .answering { request in
                if request.path == "/api/v1/setup" {
                    return SampleServer.json(#"{"required":true}"#)
                }
                return SampleServer.answer(request)
            }
        }
    }

    /// Whether the local network permission is reported as denied.
    var isLocalNetworkDenied: Bool {
        self == .localNetworkDenied
    }

    /// The notice above the address field.
    var notice: StatusMessage? {
        self == .notice ? .keyNotRevoked(keyName: "Hearthsound on iPhone") : nil
    }

    /// The address in the field.
    ///
    /// - Parameter world: The preview world, whose stub server the needs-setup state probes.
    /// - Returns: The typed address.
    @MainActor
    func address(_ world: PreviewWorld) -> String {
        switch self {
        case .empty:
            return ""
        case .notice:
            return "music.example.com"
        case .connecting:
            return world.address.absoluteString
        case .noAnswer, .localNetworkDenied:
            return "127.0.0.1:9"
        case .needsSetup:
            return world.address.absoluteString
        }
    }

    /// Starts the probe and waits for the state the scene shows.
    ///
    /// - Parameter model: The connect model.
    @MainActor
    func start(_ model: ConnectModel) async {
        switch self {
        case .empty, .notice:
            break
        case .connecting:
            model.connect()
        case .noAnswer:
            model.connect()
            await SamplePlayback.waitUntil {
                if case .failed = model.phase { return true }
                return false
            }
        case .localNetworkDenied:
            model.connect()
            await SamplePlayback.waitUntil { model.phase == .failed(.localNetworkDenied) }
        case .needsSetup:
            model.connect()
            await SamplePlayback.waitUntil { model.phase == .needsSetup }
        }
    }
}

#Preview("Connect", arguments: ConnectScene.allCases) { scene in
    PreviewHost(chrome: .none, server: scene.server, isLocalNetworkDenied: scene.isLocalNetworkDenied, prepare: { world in
        let model = world.connectModel(address: scene.address(world), notice: scene.notice)
        await scene.start(model)
        return model
    }) { model in
        ConnectView(model: model)
    }
}

#Preview("Saved Accounts") {
    PreviewHost(chrome: .none, server: .silent, prepare: { world in
        world.connectModel(
            address: "http://192.168.1.5:4399",
            savedAccounts: [SampleAccounts.second, SampleAccounts.first]
        )
    }) { model in
        ConnectView(model: model)
    }
}

#Preview("Saved Account Unreadable") {
    PreviewHost(chrome: .none, server: .silent, prepare: { world in
        let model = world.connectModel(
            address: "http://192.168.1.5:4399",
            savedAccounts: [SampleAccounts.first]
        )
        model.selectAccount(SampleAccounts.first.id)
        await SamplePlayback.waitUntil { model.phase == .failed(.accountNotReadable) }
        return model
    }) { model in
        ConnectView(model: model)
    }
}

#Preview("Add Account") {
    PreviewHost(chrome: .none, server: .silent, prepare: { world in
        world.connectModel()
    }) { model in
        ConnectView(model: model, onCancel: {})
    }
}

/// The states of the certificate sheet.
enum CertificateScene: String, PreviewScene {
    /// A certificate the server presented for the first time.
    case new = "New"
    /// A certificate whose public key differs from the saved pin.
    case changed = "Changed"

    /// Whether the key differs from the saved pin.
    var isChanged: Bool {
        self == .changed
    }

    /// The certificate the sheet shows.
    var details: CertificateDetails {
        CertificateDetails(
            name: "music.example.com",
            validFrom: Date(timeIntervalSince1970: 1_700_000_000),
            validUntil: Date(timeIntervalSince1970: 1_800_000_000),
            fingerprintSHA256: "4F2A9C1B7E3D8A60B5C4E2F1A9D7C3B8E6F0A2D4C1B9E7F3A5D2C8B6E4F1A9C3",
            publicKeySHA256: "AA"
        )
    }
}

#Preview("Certificate", arguments: CertificateScene.allCases) { scene in
    PreviewSession(chrome: .none, server: .silent) { _ in
        CertificateSheet(details: scene.details, changed: scene.isChanged, onTrust: {}, onCancel: {})
    }
}

/// The states of the sign-in form.
enum SignInScene: String, PreviewScene {
    /// The empty password form.
    case empty = "Empty"
    /// The password form with both fields filled.
    case filled = "Filled"
    /// The API key form with a key filled in.
    case apiKey = "API Key"
    /// A sign-in request in flight.
    case signingIn = "Signing In"
    /// A sign-in that the server refused.
    case wrongPassword = "Wrong Password"

    /// Sets the model's fields for the scene.
    ///
    /// - Parameter model: The sign-in model.
    @MainActor
    func apply(_ model: SignInModel) {
        switch self {
        case .empty:
            break
        case .filled:
            model.username = "sam"
            model.password = "secret"
        case .apiKey:
            model.useAPIKey(true)
            model.apiKey = "hs_7f3a9c2e1b4d8a6f"
        case .signingIn:
            model.username = "sam"
            model.password = "secret"
            model.signIn()
        case .wrongPassword:
            model.username = "sam"
            model.password = "secret"
            model.fail(.unauthorized)
        }
    }
}

#Preview("Sign In", arguments: SignInScene.allCases) { scene in
    PreviewHost(server: .silent, prepare: { world in
        let model = world.signInModel()
        scene.apply(model)
        return model
    }) { model in
        SignInView(model: model, onCancel: nil)
    }
}

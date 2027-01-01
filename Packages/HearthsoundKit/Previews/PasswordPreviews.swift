// SPDX-License-Identifier: MPL-2.0
// PasswordPreviews: the change-password page in each of its states.
import Foundation
import HSModel
import HSScreens
import HSTestSupport
import SwiftUI
@testable import HSUI

/// The states of the change-password page.
enum PasswordScene: String, PreviewScene {
    /// The empty form.
    case empty = "Empty"
    /// A field with its message.
    case fieldErrors = "Field Errors"
    /// The current password was wrong and its field is emptied.
    case wrongPassword = "Wrong Password"
    /// The change is running.
    case changing = "Changing"
    /// The password changed.
    case changed = "Changed"
    /// The device has no network connection.
    case offline = "Offline"

    /// How the server behaves.
    var server: PreviewServer {
        self == .offline ? .offline : .silent
    }

    /// Builds the form for the scene.
    ///
    /// - Parameter session: The session behind the page.
    /// - Returns: The form in its state.
    @MainActor
    func makeModel(session: SessionModel) -> PasswordModel {
        switch self {
        case .empty, .fieldErrors, .offline:
            return PasswordModel { current, new in
                await session.changePassword(current: current, new: new)
            }
        case .changing:
            return PasswordModel { _, _ in
                try? await Task.sleep(for: .seconds(3600))
                return .changed
            }
        case .wrongPassword:
            return PasswordModel { _, _ in .wrongPassword }
        case .changed:
            return PasswordModel { _, _ in .changed }
        }
    }

    /// Puts the form into the state the scene shows.
    ///
    /// - Parameter model: The form.
    @MainActor
    func prepare(_ model: PasswordModel) async {
        switch self {
        case .empty, .offline:
            break
        case .fieldErrors:
            model.current = "old-one-1"
            model.new = "short"
            model.repeatNew = "other"
            model.submit()
        case .wrongPassword:
            model.current = "old-one-1"
            model.new = "new-one-22"
            model.repeatNew = "new-one-22"
            model.submit()
            await SamplePlayback.waitUntil { model.currentError == .wrongPassword }
        case .changing:
            model.current = "old-one-1"
            model.new = "new-one-22"
            model.repeatNew = "new-one-22"
            model.submit()
            await SamplePlayback.waitUntil { model.phase == .changing }
        case .changed:
            model.current = "old-one-1"
            model.new = "new-one-22"
            model.repeatNew = "new-one-22"
            model.submit()
            await SamplePlayback.waitUntil { model.phase == .changed }
        }
    }
}

#Preview("Password", arguments: PasswordScene.allCases) { scene in
    PreviewHost(server: scene.server, prepare: { world in
        let (session, _) = world.session()
        let model = scene.makeModel(session: session)
        await scene.prepare(model)
        return (session, model)
    }) { pair in
        PasswordView(session: pair.0, model: pair.1)
    }
}

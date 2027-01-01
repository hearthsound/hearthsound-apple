// SPDX-License-Identifier: MPL-2.0
// AppView: the root view switching on the app model's top-level state.
import Foundation
import HSScreens
import SwiftUI

/// The app's root view: launching, onboarding, signed in or stored-account failed.
public struct AppView: View {
    private let model: AppModel

    /// Creates the root view around the app model.
    ///
    /// - Parameter model: The app model.
    public init(model: AppModel) {
        self.model = model
    }

    /// The current top-level screen.
    public var body: some View {
        Group {
            switch model.state {
            case .launching:
                ProgressView()
            case .signedOut(let connect):
                ConnectView(model: connect)
            case .signedIn(let session):
                SignedInView(session: session)
                    .id(ObjectIdentifier(session))
            case .failed:
                failedView
            }
        }
        .environment(model)
        .appStyle()
    }

    /// The screen shown when the saved account key could not be read.
    private var failedView: some View {
        ContentUnavailableView {
            Label {
                Text("Could not read the saved account.", bundle: #bundle)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
        } actions: {
            Button {
                model.retry()
            } label: {
                Text("Try Again", bundle: #bundle)
            }
        }
    }
}

extension View {
    /// The look every screen inherits from the root view: controls use the label color instead of the system blue.
    ///
    /// - Returns: The view with the app's tint.
    func appStyle() -> some View {
        tint(Color.primary)
    }
}

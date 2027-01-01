// SPDX-License-Identifier: MPL-2.0
// SafariView: a web page in Safari's in-app view, for connecting a service in the web client.
import SafariServices
import SwiftUI

/// Shows a web page in Safari's in-app view, with Done to close it.
struct SafariView: UIViewControllerRepresentable {
    /// The page to open.
    let url: URL

    /// Creates the Safari view for the address.
    ///
    /// - Parameter context: The representable's context.
    /// - Returns: The Safari view with a Done button.
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.dismissButtonStyle = .done
        return controller
    }

    /// Nothing to update: the address stays the same while the view is shown.
    ///
    /// - Parameters:
    ///   - controller: The Safari view.
    ///   - context: The representable's context.
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

// SPDX-License-Identifier: MPL-2.0
// RedactedURL: a URL description that hides sensitive query values and user info for logs.
import Foundation

/// A URL whose sensitive query values and user info are replaced for logging.
///
/// The query values of `apiKey`, `t`, `s`, `p`, `ticket` and `token`,
/// matched case-insensitively, become `***`, and user info is dropped.
package struct RedactedURL: CustomStringConvertible, Sendable {
    /// The query item names whose values are always hidden.
    private static let sensitiveNames: Set<String> = [
        "apikey", "t", "s", "p", "ticket", "token",
    ]

    /// The redacted text.
    package let description: String

    /// Creates a redacted description of a URL.
    ///
    /// - Parameter url: The URL to describe.
    package init(_ url: URL) {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            let scheme = url.scheme ?? "?"
            let host = url.host ?? "?"
            description = "\(scheme)://\(host)\(url.path)"
            return
        }
        components.user = nil
        components.password = nil
        if let items = components.queryItems {
            components.queryItems = items.map { item in
                if Self.sensitiveNames.contains(item.name.lowercased()) {
                    return URLQueryItem(name: item.name, value: "***")
                }
                return item
            }
        }
        if let string = components.string {
            description = string
        } else {
            description = "\(components.scheme ?? "?")://\(components.host ?? "?")\(components.path)"
        }
    }
}

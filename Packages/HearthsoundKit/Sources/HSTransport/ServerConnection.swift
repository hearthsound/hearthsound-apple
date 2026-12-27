// SPDX-License-Identifier: MPL-2.0
// ServerConnection: builds native, Subsonic form and media requests for one server.
import Foundation

/// How the app reaches one Hearthsound server.
///
/// The address may carry a path prefix; every request appends to it, so a
/// proxy that mounts the server below `/music` works.
package struct ServerConnection: Hashable, Sendable {
    /// The server base address, without a trailing slash.
    package let address: URL
    /// The API key sent with requests, when the account has one.
    package let apiKey: String?
    /// The client name sent with Subsonic requests.
    package let clientName: String

    /// The default timeout of requests built here, in seconds.
    package static let defaultTimeout: TimeInterval = 30

    /// Creates a connection to a server.
    ///
    /// - Parameters:
    ///   - address: The base address, which may include a path prefix.
    ///   - apiKey: The API key, or nil before sign-in.
    ///   - clientName: The Subsonic client name.
    package init(address: URL, apiKey: String? = nil, clientName: String) {
        self.address = address
        self.apiKey = apiKey
        self.clientName = clientName
    }

    /// Builds a request for the native API below `/api/v1`.
    ///
    /// - Parameters:
    ///   - path: The path below `/api/v1`, with or without a leading slash.
    ///   - query: The query items, in order.
    ///   - method: The HTTP method.
    ///   - headers: Additional headers; a caller-supplied `Authorization` wins.
    ///   - body: The body, sent as JSON when no `Content-Type` header is given.
    /// - Returns: The request with the bearer header when a key is present.
    package func native(
        _ path: String,
        query: [(String, String)] = [],
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil
    ) -> URLRequest {
        let fullPath = "/api/v1" + Self.leadingSlash(path)
        var request = URLRequest(
            url: url(path: fullPath, query: query),
            timeoutInterval: Self.defaultTimeout
        )
        request.httpMethod = method
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let apiKey, !apiKey.isEmpty,
           request.value(forHTTPHeaderField: "Authorization") == nil {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        return request
    }

    /// Builds a Subsonic `/rest` POST request with a form body.
    ///
    /// The body carries `f=json`, `v=1.16.1`, `c`, `hearthsound=1`, the
    /// `apiKey` when present, and then the caller's parameters.
    ///
    /// - Parameters:
    ///   - endpoint: The endpoint name, with or without a leading slash.
    ///   - params: The caller's parameters.
    /// - Returns: A POST request whose URL holds no API key.
    package func rest(_ endpoint: String, _ params: [(String, String)]) -> URLRequest {
        let all = baseParameters() + params
        let path = "/rest/" + Self.trimmedEndpoint(endpoint)
        var request = URLRequest(
            url: url(path: path, query: []),
            timeoutInterval: Self.defaultTimeout
        )
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody(all)
        return request
    }

    /// Builds a Subsonic `/rest` GET request with the parameters in the query.
    ///
    /// Used for media endpoints, which are fetched with GET.
    ///
    /// - Parameters:
    ///   - endpoint: The endpoint name, with or without a leading slash.
    ///   - params: The caller's parameters.
    /// - Returns: A GET request with the same base parameters in the query.
    package func media(_ endpoint: String, _ params: [(String, String)]) -> URLRequest {
        let all = baseParameters() + params
        let path = "/rest/" + Self.trimmedEndpoint(endpoint)
        var request = URLRequest(
            url: url(path: path, query: all),
            timeoutInterval: Self.defaultTimeout
        )
        request.httpMethod = "GET"
        return request
    }

    /// The protocol and vendor parameters every Subsonic request carries.
    private func baseParameters() -> [(String, String)] {
        var items: [(String, String)] = [
            ("f", "json"),
            ("v", "1.16.1"),
            ("c", clientName),
            ("hearthsound", "1"),
        ]
        if let apiKey, !apiKey.isEmpty {
            items.append(("apiKey", apiKey))
        }
        return items
    }

    /// Appends a path to the address prefix and sets the query.
    private func url(path: String, query: [(String, String)]) -> URL {
        guard var components = URLComponents(url: address, resolvingAgainstBaseURL: false) else {
            return address
        }
        var prefix = components.path
        while prefix.hasSuffix("/") {
            prefix.removeLast()
        }
        components.path = prefix + Self.leadingSlash(path)
        components.queryItems = query.isEmpty
            ? nil
            : query.map { URLQueryItem(name: $0.0, value: $0.1) }
        return components.url ?? address
    }

    /// Adds a leading slash to a path, unless it already has one.
    private static func leadingSlash(_ path: String) -> String {
        path.hasPrefix("/") ? path : "/" + path
    }

    /// Removes any leading slashes from an endpoint name.
    private static func trimmedEndpoint(_ endpoint: String) -> String {
        var name = endpoint
        while name.hasPrefix("/") {
            name.removeFirst()
        }
        return name
    }

    /// Percent-encodes parameters and joins them into a form body.
    private static func formBody(_ params: [(String, String)]) -> Data {
        let pairs = params.map { "\(formEncode($0.0))=\(formEncode($0.1))" }
        return Data(pairs.joined(separator: "&").utf8)
    }

    /// Percent-encodes one form component.
    private static func formEncode(_ value: String) -> String {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

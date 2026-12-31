// SPDX-License-Identifier: MPL-2.0
// NativeTransport: a generated-client transport over HTTPClient and the bearer middleware.
package import Foundation
import HSModel
import HSTransport
import HTTPTypes
package import OpenAPIRuntime

/// Per-call metadata that generated operation outputs do not carry.
final class NativeCallContext: @unchecked Sendable {
    /// The `Retry-After` header of the response, in seconds.
    var retryAfter: TimeInterval?
    /// The request timeout in seconds, when the call needs more than the default.
    var timeout: TimeInterval?
}

/// The task-local slot holding the current native call's metadata.
enum NativeCallContextKey {
    @TaskLocal static var current: NativeCallContext?
}

/// A generated-client transport that sends requests through `HTTPClient`.
///
/// Each generated request path is appended to the server address's path
/// prefix, so a server mounted below `/music` works.
package struct NativeTransport: ClientTransport {
    private let http: HTTPClient

    /// Creates a transport over an HTTP client.
    ///
    /// - Parameter http: The client that sends each request.
    package init(http: HTTPClient) {
        self.http = http
    }

    /// Performs one generated request and returns its response.
    ///
    /// - Parameters:
    ///   - request: The serialized generated request.
    ///   - body: The request body, when there is one.
    ///   - baseURL: The server address, which may have a path prefix.
    ///   - operationID: The generated operation identifier.
    /// - Returns: The HTTP response and its body.
    /// - Throws: An `HSError` when the request fails.
    package func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard let url = Self.url(baseURL: baseURL, path: request.path ?? "") else {
            throw HSError.unreachable
        }
        let timeout = NativeCallContextKey.current?.timeout ?? ServerConnection.defaultTimeout
        var urlRequest = URLRequest(url: url, timeoutInterval: timeout)
        urlRequest.httpMethod = request.method.rawValue
        for field in request.headerFields {
            urlRequest.setValue(field.value, forHTTPHeaderField: field.name.rawName)
        }
        if let body {
            urlRequest.httpBody = try await Data(collecting: body, upTo: 32 << 20)
        }

        let (data, response) = try await http.data(for: urlRequest)
        if let context = NativeCallContextKey.current {
            context.retryAfter = HTTPHeaderLookup.retryAfter(in: response)
        }

        var fields = HTTPFields()
        for (key, value) in response.allHeaderFields {
            guard let name = HTTPField.Name(String(describing: key)) else { continue }
            fields.append(HTTPField(name: name, value: String(describing: value)))
        }
        let httpResponse = HTTPResponse(
            status: .init(code: response.statusCode),
            headerFields: fields
        )
        return (httpResponse, data.isEmpty ? nil : HTTPBody(data))
    }

    /// Joins a path and query onto a base URL's path prefix.
    private static func url(baseURL: URL, path: String) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let encodedPath = String(parts.first ?? "")
        var prefix = components.percentEncodedPath
        while prefix.hasSuffix("/") {
            prefix.removeLast()
        }
        let suffix = encodedPath.hasPrefix("/") ? encodedPath : "/" + encodedPath
        components.percentEncodedPath = prefix + suffix
        if parts.count > 1, !parts[1].isEmpty {
            components.percentEncodedQuery = String(parts[1])
        } else {
            components.percentEncodedQuery = nil
        }
        return components.url
    }
}

/// A generated-client middleware that adds the account's bearer key.
package struct BearerMiddleware: ClientMiddleware {
    private let apiKey: String

    /// Creates a middleware for an API key.
    ///
    /// - Parameter apiKey: The key sent in the `Authorization` header.
    package init(apiKey: String) {
        self.apiKey = apiKey
    }

    /// Adds the `Authorization` header and forwards the request.
    package func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        request.headerFields[.authorization] = "Bearer \(apiKey)"
        return try await next(request, body, baseURL)
    }
}

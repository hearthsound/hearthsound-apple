// SPDX-License-Identifier: MPL-2.0
// ProblemMapping: maps native API problem responses and wrapped errors to HSError.
@diagnose(UnusedImportAccess, as: ignored)
package import Foundation
import HSModel
import HTTPTypes
@diagnose(UnusedImportAccess, as: ignored)
package import OpenAPIRuntime

/// Maps native API problem responses to `HSError`.
enum NativeProblemMapping {
    /// Maps a status code and optional problem fields to an error.
    ///
    /// - Parameters:
    ///   - status: The HTTP status code.
    ///   - code: The problem code, when a problem document was present.
    ///   - detail: The problem detail, when a problem document was present.
    ///   - retryAfter: The `Retry-After` header in seconds, when present.
    /// - Returns: The matching `HSError`.
    static func error(
        status: Int,
        code: String? = nil,
        detail: String? = nil,
        retryAfter: TimeInterval? = nil
    ) -> HSError {
        switch status {
        case 401:
            return .unauthorized
        case 403:
            return .forbidden(reason: code)
        case 404:
            return .notFound
        case 409:
            return .conflict(detail: detail)
        case 429:
            return .rateLimited(after: retryAfter)
        case 503:
            return .unavailable(after: retryAfter)
        case 400, 413, 415, 422:
            return .invalid(detail: detail)
        default:
            return .server(status: status)
        }
    }

    /// Maps a raw response that may hold a problem document.
    ///
    /// - Parameters:
    ///   - status: The HTTP status code.
    ///   - body: The response body.
    ///   - retryAfter: The `Retry-After` header in seconds, when present.
    /// - Returns: The matching `HSError`.
    static func error(status: Int, body: Data, retryAfter: TimeInterval?) -> HSError {
        let problem = try? JSONDecoder().decode(Components.Schemas.Problem.self, from: body)
        return error(
            status: status,
            code: problem?.code,
            detail: problem?.detail,
            retryAfter: retryAfter
        )
    }

    /// Decodes a problem document from an OpenAPI body.
    ///
    /// - Parameter body: The body to read; it is consumed when present.
    /// - Returns: The problem, or nil when the body is absent or not a problem document.
    static func problem(from body: HTTPBody?) async -> Components.Schemas.Problem? {
        guard let body,
              let data = try? await Data(collecting: body, upTo: 1 << 20)
        else { return nil }
        return try? JSONDecoder().decode(Components.Schemas.Problem.self, from: data)
    }

    /// Maps an undocumented response payload.
    ///
    /// - Parameters:
    ///   - status: The HTTP status code.
    ///   - payload: The undocumented payload, whose body may hold a problem document.
    ///   - retryAfter: The `Retry-After` header in seconds, when present.
    /// - Returns: The matching `HSError`.
    static func error(
        status: Int,
        payload: UndocumentedPayload,
        retryAfter: TimeInterval?
    ) async -> HSError {
        let problem = await problem(from: payload.body)
        return error(
            status: status,
            code: problem?.code,
            detail: problem?.detail,
            retryAfter: retryAfter
        )
    }
}

/// Recovers an `HSError` from the errors the generated client wraps.
enum NativeErrorUnwrap {
    /// Walks the generated client's error wrapping for an `HSError`.
    ///
    /// The OpenAPI runtime wraps transport errors in an internal error enum
    /// before placing them in a `ClientError`; this finds the original
    /// `HSError` among the wrapped values.
    ///
    /// - Parameters:
    ///   - error: The error to inspect.
    ///   - depth: The current recursion depth, to bound the walk.
    /// - Returns: The wrapped `HSError`, or nil when there is none.
    static func hsError(from error: any Error, depth: Int = 0) -> HSError? {
        if let error = error as? HSError { return error }
        guard depth < 8 else { return nil }
        if let clientError = error as? ClientError {
            return hsError(from: clientError.underlyingError, depth: depth + 1)
        }
        for child in Mirror(reflecting: error).children {
            if let nested = child.value as? any Error,
               let found = hsError(from: nested, depth: depth + 1) {
                return found
            }
        }
        return nil
    }
}

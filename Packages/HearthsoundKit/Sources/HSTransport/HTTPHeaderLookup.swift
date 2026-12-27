// SPDX-License-Identifier: MPL-2.0
// HTTPHeaderLookup: case-insensitive response header lookups over HTTPURLResponse.
import Foundation

/// Case-insensitive lookups for `HTTPURLResponse` headers.
package enum HTTPHeaderLookup {
    /// Every value for a header name, matched case-insensitively.
    ///
    /// - Parameters:
    ///   - name: The header name, in any case.
    ///   - response: The response to look in.
    /// - Returns: The values in dictionary order, empty when the header is absent.
    package static func allValues(_ name: String, in response: HTTPURLResponse) -> [String] {
        let target = name.lowercased()
        var values: [String] = []
        for (key, value) in response.allHeaderFields {
            if String(describing: key).lowercased() == target {
                values.append(String(describing: value))
            }
        }
        return values
    }

    /// The values for a header name joined by commas, or nil when absent.
    ///
    /// - Parameters:
    ///   - name: The header name, in any case.
    ///   - response: The response to look in.
    /// - Returns: The joined values, or nil when the header is absent.
    package static func value(_ name: String, in response: HTTPURLResponse) -> String? {
        let values = allValues(name, in: response)
        return values.isEmpty ? nil : values.joined(separator: ", ")
    }

    /// The `Retry-After` value in seconds, when the header holds a number.
    ///
    /// - Parameter response: The response to look in.
    /// - Returns: The non-negative wait in seconds, or nil when absent or not numeric.
    package static func retryAfter(in response: HTTPURLResponse) -> TimeInterval? {
        guard let raw = value("Retry-After", in: response)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = TimeInterval(raw)
        else { return nil }
        return max(0, seconds)
    }
}

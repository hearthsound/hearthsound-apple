// SPDX-License-Identifier: MPL-2.0
// JSONValue: JSON kept as it came, for the parts of a service a server describes loosely.
import Foundation

/// A JSON value of any shape: a scalar, an array or an object.
///
/// Used where the server's schema types a field as an open object, such as a service's form schema
/// and stored configuration. Whole numbers are written back without a fraction, so a value that
/// came as an integer goes out as one.
package enum JSONValue: Hashable, Sendable {
    /// JSON `null`.
    case null
    /// A boolean.
    case bool(Bool)
    /// A number.
    case number(Double)
    /// A string.
    case string(String)
    /// An array, in order.
    case array([JSONValue])
    /// An object, keyed by property name.
    case object([String: JSONValue])
}

extension JSONValue: Codable {
    /// Decodes any JSON value.
    ///
    /// - Parameter decoder: The decoder to read from.
    /// - Throws: A decoding error when the value is none of the six kinds.
    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Not a JSON value."
            )
        }
    }

    /// Encodes the value. Whole numbers are written without a fraction.
    ///
    /// - Parameter encoder: The encoder to write to.
    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .number(let value):
            if value.isFinite, value == value.rounded(), abs(value) < 1e15 {
                try container.encode(Int64(value))
            } else {
                try container.encode(value)
            }
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

extension JSONValue {
    /// The value as a string, when it is one.
    package var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// The value as a boolean, when it is one.
    package var bool: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// The value as a number, when it is one.
    package var double: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    /// The value as an integer, when it is a whole number.
    package var int: Int? {
        guard case .number(let value) = self, value.isFinite, value == value.rounded() else {
            return nil
        }
        return Int(value)
    }

    /// The value as an array, when it is one.
    package var array: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    /// The value as an object, when it is one.
    package var object: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// The value at a property of an object, when the value is an object.
    ///
    /// - Parameter key: The property name.
    /// - Returns: The property's value, or nil when the value is not an object or has no such key.
    package subscript(key: String) -> JSONValue? {
        object?[key]
    }

    /// The value at a path of nested object properties.
    ///
    /// - Parameter path: The property names, from the top.
    /// - Returns: The value at the end of the path, or nil when something along it is missing.
    package func value(at path: [String]) -> JSONValue? {
        var current: JSONValue = self
        for name in path {
            guard case .object(let object) = current, let next = object[name] else { return nil }
            current = next
        }
        return current
    }

    /// The value as text for display: a string as it is, a number without a needless fraction,
    /// a boolean as `true` or `false`, and nil for an object, an array or null.
    package var text: String? {
        switch self {
        case .string(let value):
            return value
        case .number(let value):
            if value.isFinite, value == value.rounded(), abs(value) < 1e15 {
                return String(Int64(value))
            }
            return String(value)
        case .bool(let value):
            return value ? "true" : "false"
        case .null, .array, .object:
            return nil
        }
    }
}

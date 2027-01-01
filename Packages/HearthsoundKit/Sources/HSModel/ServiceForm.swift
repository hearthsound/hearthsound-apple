// SPDX-License-Identifier: MPL-2.0
// ServiceForm: the linking form of a service, read from its JSON schema and UI schema, and the draft edited from it.
import Foundation

/// The form that links a service account, shaped by the service's JSON schema and UI schema.
///
/// The form carries one field per property of the configuration schema, in the order the UI schema
/// lays them out, or one field per property with the required ones first when there is no UI schema.
package struct ServiceForm: Hashable, Sendable {
    /// One item of a section: a line of text or a field.
    package enum Item: Hashable, Sendable {
        /// A line of text from a `Label` element.
        case label(String)
        /// One configuration field.
        case field(Field)
    }

    /// One section of the form.
    package struct Group: Hashable, Sendable {
        /// The section's heading, when it has one.
        package let label: String?
        /// The items of the section, in order.
        package let items: [Item]

        /// Creates a section.
        ///
        /// - Parameters:
        ///   - label: The heading, when there is one.
        ///   - items: The items in order.
        package init(label: String?, items: [Item]) {
            self.label = label
            self.items = items
        }
    }

    /// What a field holds and how it is edited.
    package enum Kind: Hashable, Sendable {
        /// A line of text.
        case text
        /// A secret the server never sends back; an empty field keeps the stored one.
        case secret
        /// A web address.
        case url
        /// A choice among the values the schema lists.
        case enumeration(options: [JSONValue])
        /// A whole number, with the bounds the schema names when it names them.
        case integer(minimum: Double?, maximum: Double?)
        /// A number, with the bounds the schema names when it names them.
        case number(minimum: Double?, maximum: Double?)
        /// An on-and-off switch.
        case toggle
        /// A list of strings, one per line.
        case stringList
        /// A value the form cannot edit; it goes back unchanged.
        case unsupported
    }

    /// One configuration field of the form.
    package struct Field: Hashable, Sendable {
        /// The property names from the top of the configuration to this value.
        package let path: [String]
        /// The label shown above the field.
        package let label: String
        /// The line of explanation below the label, when the schema has one.
        package let description: String?
        /// Whether the service requires a value.
        package let isRequired: Bool
        /// What the field holds and how it is edited.
        package let kind: Kind
        /// The value the form shows when the stored configuration has none.
        package let defaultValue: JSONValue?

        /// The field's key in a draft: its path joined by slashes.
        package var key: String {
            path.joined(separator: "/")
        }

        /// Creates a field.
        ///
        /// - Parameters:
        ///   - path: The property names from the top of the configuration to this value.
        ///   - label: The label shown above the field.
        ///   - description: The line of explanation below the label, when the schema has one.
        ///   - isRequired: Whether the service requires a value.
        ///   - kind: What the field holds and how it is edited.
        ///   - defaultValue: The value shown when the stored configuration has none.
        package init(
            path: [String],
            label: String,
            description: String? = nil,
            isRequired: Bool,
            kind: Kind,
            defaultValue: JSONValue? = nil
        ) {
            self.path = path
            self.label = label
            self.description = description
            self.isRequired = isRequired
            self.kind = kind
            self.defaultValue = defaultValue
        }
    }

    /// The sections of the form, in order.
    package let groups: [Group]
    /// Every field of the form, in the order the sections show them.
    package let fields: [Field]

    /// Reads the form from a configuration schema and its optional UI schema.
    ///
    /// Returns nil when the schema is not an object of properties the form can show, or when no
    /// element of the UI schema names a property of it.
    ///
    /// - Parameters:
    ///   - schema: The JSON Schema of the configuration object.
    ///   - uiSchema: The UI schema laying the form out, or nil to show every property.
    package init?(schema: JSONValue, uiSchema: JSONValue?) {
        guard case .object(let root) = schema,
              case .object(let properties)? = root["properties"],
              !properties.isEmpty
        else {
            return nil
        }
        var groups: [Group] = []
        var items: [Item] = []
        var sectionLabel: String?

        func closeSection() {
            if !items.isEmpty {
                groups.append(Group(label: sectionLabel, items: items))
            }
            items = []
            sectionLabel = nil
        }

        func walk(_ element: JSONValue) {
            guard case .object(let node) = element else { return }
            switch node["type"]?.string ?? "" {
            case "VerticalLayout", "HorizontalLayout":
                for child in node["elements"]?.array ?? [] {
                    walk(child)
                }
            case "Group":
                let outer = sectionLabel
                closeSection()
                sectionLabel = node["label"]?.string
                for child in node["elements"]?.array ?? [] {
                    walk(child)
                }
                closeSection()
                sectionLabel = outer
            case "Label":
                if let text = node["text"]?.string, !text.isEmpty {
                    items.append(.label(text))
                }
            case "Control":
                guard let scope = node["scope"]?.string,
                      let resolved = Self.resolve(scope: scope, in: schema),
                      let field = Self.field(
                          path: resolved.path,
                          schema: resolved.schema,
                          isRequired: resolved.isRequired,
                          label: node["label"]?.string
                      )
                else {
                    return
                }
                items.append(.field(field))
            default:
                break
            }
        }

        if let uiSchema, uiSchema != .null {
            walk(uiSchema)
            closeSection()
        } else {
            let required = Set((schema["required"]?.array ?? []).compactMap(\.string))
            let names = properties.keys.sorted { left, right in
                let leftRequired = required.contains(left)
                let rightRequired = required.contains(right)
                if leftRequired != rightRequired {
                    return leftRequired
                }
                return left < right
            }
            for name in names {
                guard let property = properties[name],
                      let field = Self.field(
                          path: [name],
                          schema: property,
                          isRequired: required.contains(name),
                          label: nil
                      )
                else {
                    continue
                }
                items.append(.field(field))
            }
            closeSection()
        }

        let fields = groups.flatMap(\.items).compactMap { item -> Field? in
            if case .field(let field) = item { return field }
            return nil
        }
        guard !fields.isEmpty else { return nil }
        self.groups = groups
        self.fields = fields
    }

    /// Builds one field from a property's schema.
    ///
    /// - Parameters:
    ///   - path: The property names from the top to this value.
    ///   - schema: The property's schema.
    ///   - isRequired: Whether the object that holds the property requires it.
    ///   - label: The label a UI schema control names, when it names one.
    /// - Returns: The field, or nil when the property is not a schema object.
    private static func field(
        path: [String],
        schema: JSONValue,
        isRequired: Bool,
        label: String?
    ) -> Field? {
        guard case .object(let object) = schema else { return nil }
        let name = label ?? object["title"]?.string ?? path.last ?? ""
        return Field(
            path: path,
            label: name,
            description: object["description"]?.string,
            isRequired: isRequired,
            kind: kind(of: object),
            defaultValue: object["default"]
        )
    }

    /// Reads what a property's schema says about how the field is edited.
    ///
    /// - Parameter schema: The property's schema.
    /// - Returns: The kind of field, or `.unsupported` for a value the form does not edit.
    private static func kind(of schema: [String: JSONValue]) -> Kind {
        let isWriteOnly = schema["writeOnly"]?.bool == true
        let type: String?
        if let name = schema["type"]?.string {
            type = name
        } else {
            // A nullable type such as ["string", "null"] is its other type.
            type = schema["type"]?.array?.compactMap(\.string).first { $0 != "null" }
        }
        if isWriteOnly, type != "string" {
            return .unsupported
        }
        if let options = schema["enum"]?.array, !options.isEmpty {
            return .enumeration(options: options)
        }
        switch type {
        case "string":
            if isWriteOnly {
                return .secret
            }
            return schema["format"]?.string == "uri" ? .url : .text
        case "integer":
            return .integer(minimum: schema["minimum"]?.double, maximum: schema["maximum"]?.double)
        case "number":
            return .number(minimum: schema["minimum"]?.double, maximum: schema["maximum"]?.double)
        case "boolean":
            return .toggle
        case "array":
            return schema["items"]?["type"]?.string == "string" ? .stringList : .unsupported
        default:
            return .unsupported
        }
    }

    /// Resolves a UI schema scope to the property it names.
    ///
    /// - Parameters:
    ///   - scope: The scope, such as `#/properties/server/properties/port`.
    ///   - schema: The configuration schema at the top.
    /// - Returns: The property's path, its schema and whether its object requires it, or nil when the
    ///   scope names no property of the schema.
    private static func resolve(
        scope: String,
        in schema: JSONValue
    ) -> (path: [String], schema: JSONValue, isRequired: Bool)? {
        var text = scope
        if text.hasPrefix("#") {
            text.removeFirst()
        }
        if text.hasPrefix("/") {
            text.removeFirst()
        }
        let parts = text.split(separator: "/").map(String.init)
        guard !parts.isEmpty, parts.count % 2 == 0 else { return nil }
        var path: [String] = []
        var node = schema
        var isRequired = false
        var index = 0
        while index < parts.count {
            guard parts[index] == "properties", index + 1 < parts.count else { return nil }
            let name = parts[index + 1]
            let required = (node["required"]?.array ?? []).compactMap(\.string)
            guard let next = node["properties"]?[name] else { return nil }
            path.append(name)
            node = next
            isRequired = required.contains(name)
            index += 2
        }
        return (path, node, isRequired)
    }
}

/// The values a listener typed into a service form, kept apart from the stored configuration.
///
/// The draft starts from the whole stored configuration and changes only the paths the listener edited,
/// so a value the form does not show, and every `[sealed]`, goes back unchanged.
package struct ServiceDraft: Hashable, Sendable {
    /// The value of one field, as the form holds it.
    package enum Value: Hashable, Sendable {
        /// The text of a text, secret, web address, number or line-list field.
        case text(String)
        /// An on-and-off switch.
        case flag(Bool)
        /// The chosen option of a list field, or nil for Not Set.
        case choice(JSONValue?)
    }

    /// The form the draft edits.
    package let form: ServiceForm
    /// Whether the account linked the service, which decides whether a change is needed to save.
    package let isLinked: Bool

    private let stored: [String: JSONValue]
    private var values: [String: Value]
    private var edited: Set<String>

    /// Starts a draft from a stored configuration.
    ///
    /// A field without a stored value shows the schema's default; a secret field always starts empty,
    /// with its stored value kept unless the listener types a new one.
    ///
    /// - Parameters:
    ///   - form: The form to edit.
    ///   - config: The stored configuration, with `[sealed]` in place of every write-only value.
    ///   - isLinked: Whether the account linked the service.
    package init(form: ServiceForm, config: [String: JSONValue], isLinked: Bool) {
        self.form = form
        self.isLinked = isLinked
        self.stored = config
        var values: [String: Value] = [:]
        for field in form.fields {
            let storedValue = JSONValue.object(config).value(at: field.path)
            let baseline = storedValue ?? field.defaultValue
            switch field.kind {
            case .text, .url, .integer, .number:
                values[field.key] = .text(baseline?.text ?? "")
            case .secret:
                values[field.key] = .text("")
            case .toggle:
                values[field.key] = .flag(baseline?.bool ?? false)
            case .enumeration:
                values[field.key] = .choice(baseline)
            case .stringList:
                let lines = (baseline?.array ?? []).compactMap(\.string)
                values[field.key] = .text(lines.joined(separator: "\n"))
            case .unsupported:
                values[field.key] = .text("")
            }
        }
        self.values = values
        self.edited = []
    }

    /// The value of one field, and the setter that edits it.
    package subscript(field: ServiceForm.Field) -> Value {
        get { values[field.key] ?? .text("") }
        set {
            values[field.key] = newValue
            edited.insert(field.key)
        }
    }

    /// The text a text, secret, web address, number or line-list field holds.
    ///
    /// - Parameter field: The field.
    /// - Returns: The text, empty when the field holds none.
    package func text(for field: ServiceForm.Field) -> String {
        if case .text(let text) = self[field] { return text }
        return ""
    }

    /// Whether a secret field has a stored value, which its empty field shows as "Saved".
    ///
    /// - Parameter field: The field.
    /// - Returns: True when the configuration already holds a value for it.
    package func hasStoredValue(_ field: ServiceForm.Field) -> Bool {
        storedValue(field) != nil
    }

    /// The switch of a toggle field.
    ///
    /// - Parameter field: The field.
    /// - Returns: True when the switch is on.
    package func flag(for field: ServiceForm.Field) -> Bool {
        if case .flag(let flag) = self[field] { return flag }
        return false
    }

    /// The chosen option of a list field.
    ///
    /// - Parameter field: The field.
    /// - Returns: The chosen value, or nil for Not Set.
    package func choice(for field: ServiceForm.Field) -> JSONValue? {
        if case .choice(let choice) = self[field] { return choice }
        return nil
    }

    /// Sets the text of a text, secret, web address, number or line-list field.
    ///
    /// - Parameters:
    ///   - text: The text typed.
    ///   - field: The field.
    package mutating func setText(_ text: String, for field: ServiceForm.Field) {
        self[field] = .text(text)
    }

    /// Sets the switch of a toggle field.
    ///
    /// - Parameters:
    ///   - flag: The new switch position.
    ///   - field: The field.
    package mutating func setFlag(_ flag: Bool, for field: ServiceForm.Field) {
        self[field] = .flag(flag)
    }

    /// Sets the chosen option of a list field.
    ///
    /// - Parameters:
    ///   - choice: The chosen value, or nil for Not Set.
    ///   - field: The field.
    package mutating func setChoice(_ choice: JSONValue?, for field: ServiceForm.Field) {
        self[field] = .choice(choice)
    }

    /// The value the form holds for a field, as JSON; nil when the field has no value.
    ///
    /// A secret the listener did not retype keeps the stored value. A text, number or list field that
    /// shows nothing has no value. A required switch always has one.
    ///
    /// - Parameter field: The field.
    /// - Returns: The value, or nil when the field has none.
    package func value(for field: ServiceForm.Field) -> JSONValue? {
        switch field.kind {
        case .unsupported:
            return storedValue(field)
        case .secret:
            let text = text(for: field)
            return text.isEmpty ? storedValue(field) : .string(text)
        case .text, .url:
            let text = text(for: field)
            return text.isEmpty ? nil : .string(text)
        case .integer:
            guard let number = number(for: field), number == number.rounded() else { return nil }
            return .number(number)
        case .number:
            guard let number = number(for: field) else { return nil }
            return .number(number)
        case .toggle:
            return .bool(flag(for: field))
        case .enumeration:
            return choice(for: field)
        case .stringList:
            let lines = Self.lines(text(for: field))
            return lines.isEmpty ? nil : .array(lines.map { .string($0) })
        }
    }

    /// Whether one field differs from what the server stored or would fill in.
    ///
    /// A field the listener did not touch is never changed; one set back to the stored value or the
    /// schema's default is not either.
    ///
    /// - Parameter field: The field.
    /// - Returns: True when the field carries an edit to send.
    package func isChanged(_ field: ServiceForm.Field) -> Bool {
        guard edited.contains(field.key), field.kind != .unsupported else { return false }
        if case .secret = field.kind {
            return !text(for: field).isEmpty
        }
        return value(for: field) != (storedValue(field) ?? field.defaultValue)
    }

    /// Whether anything the listener can edit differs.
    package var isChanged: Bool {
        form.fields.contains { isChanged($0) }
    }

    /// Whether the form can be sent.
    ///
    /// Every required field must have a value, every number must parse and lie within its bounds, and a
    /// linked service needs a change to send. The server checks the rest and answers with its reason.
    package var canSave: Bool {
        for field in form.fields {
            switch field.kind {
            case .unsupported:
                if field.isRequired, value(for: field) == nil { return false }
                continue
            case .integer(let minimum, let maximum):
                let trimmed = text(for: field).trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else {
                    if field.isRequired { return false }
                    continue
                }
                guard let number = number(for: field), number == number.rounded() else { return false }
                guard Self.inRange(number, minimum: minimum, maximum: maximum) else { return false }
            case .number(let minimum, let maximum):
                let trimmed = text(for: field).trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else {
                    if field.isRequired { return false }
                    continue
                }
                guard let number = number(for: field) else { return false }
                guard Self.inRange(number, minimum: minimum, maximum: maximum) else { return false }
            default:
                if field.isRequired, value(for: field) == nil { return false }
            }
        }
        return !isLinked || isChanged
    }

    /// The configuration to send: the stored one with the edited values in their places and the
    /// emptied optional fields left out.
    ///
    /// A value the form does not show goes back unchanged, and so does every `[sealed]`. A required
    /// switch with no stored value and no default is sent as it shows.
    package var config: [String: JSONValue] {
        var result = stored
        for field in form.fields {
            if case .unsupported = field.kind { continue }
            if isChanged(field) {
                if let value = value(for: field) {
                    Self.set(value, at: field.path, in: &result)
                } else {
                    Self.remove(at: field.path, in: &result)
                }
            } else if field.isRequired, case .toggle = field.kind,
                      storedValue(field) == nil, field.defaultValue == nil {
                Self.set(.bool(flag(for: field)), at: field.path, in: &result)
            } else if field.defaultValue != nil, storedValue(field) == nil, field.path.count > 1,
                      !hasParent(of: field.path, in: stored),
                      let value = value(for: field) {
                // The server fills defaults into an object that exists; a missing one is sent whole.
                Self.set(value, at: field.path, in: &result)
            }
        }
        return result
    }

    /// Whether the object that holds a path exists in a configuration.
    ///
    /// - Parameters:
    ///   - path: The property names from the top.
    ///   - root: The stored configuration.
    /// - Returns: True when every object above the last name is there.
    private func hasParent(of path: [String], in root: [String: JSONValue]) -> Bool {
        guard path.count > 1 else { return true }
        var node = JSONValue.object(root)
        for name in path.dropLast() {
            guard case .object(let object) = node, let next = object[name] else { return false }
            node = next
        }
        return true
    }

    /// The value the server stored at a field's path.
    ///
    /// - Parameter field: The field.
    /// - Returns: The stored value, or nil when there is none.
    private func storedValue(_ field: ServiceForm.Field) -> JSONValue? {
        JSONValue.object(stored).value(at: field.path)
    }

    /// Parses a number field's text.
    ///
    /// - Parameter field: The field.
    /// - Returns: The number, or nil when the text is empty or not a number.
    private func number(for field: ServiceForm.Field) -> Double? {
        let trimmed = text(for: field).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    /// Whether a number lies within the bounds the schema names.
    ///
    /// - Parameters:
    ///   - value: The number.
    ///   - minimum: The lower bound, when the schema names one.
    ///   - maximum: The upper bound, when the schema names one.
    /// - Returns: True when the number is inside both bounds.
    private static func inRange(_ value: Double, minimum: Double?, maximum: Double?) -> Bool {
        if let minimum, value < minimum { return false }
        if let maximum, value > maximum { return false }
        return true
    }

    /// Splits the text of a line-list field into its entries.
    ///
    /// - Parameter text: The text, one entry per line.
    /// - Returns: The trimmed non-empty lines.
    private static func lines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Writes a value at a path of a configuration, copying the objects on the way down.
    ///
    /// - Parameters:
    ///   - value: The value to write.
    ///   - path: The property names from the top.
    ///   - root: The configuration to change.
    private static func set(_ value: JSONValue, at path: [String], in root: inout [String: JSONValue]) {
        guard let first = path.first else { return }
        guard path.count > 1 else {
            root[first] = value
            return
        }
        var child = root[first]?.object ?? [:]
        set(value, at: Array(path.dropFirst()), in: &child)
        root[first] = .object(child)
    }

    /// Removes the value at a path of a configuration, dropping an object left empty.
    ///
    /// - Parameters:
    ///   - path: The property names from the top.
    ///   - root: The configuration to change.
    private static func remove(at path: [String], in root: inout [String: JSONValue]) {
        guard let first = path.first else { return }
        guard path.count > 1 else {
            root.removeValue(forKey: first)
            return
        }
        guard var child = root[first]?.object else { return }
        remove(at: Array(path.dropFirst()), in: &child)
        root[first] = .object(child)
    }
}

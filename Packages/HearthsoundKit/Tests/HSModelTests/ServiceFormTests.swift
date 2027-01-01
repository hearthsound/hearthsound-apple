// SPDX-License-Identifier: MPL-2.0
// ServiceFormTests: the service form's fields and the draft that keeps stored values untouched.
import Foundation
import HSModel
import Testing

@Suite("Service Form")
struct ServiceFormTests {
    /// Decodes a JSON value from a literal.
    ///
    /// - Parameter text: The JSON text.
    /// - Returns: The decoded value.
    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    /// The ListenBrainz user schema as its manifest declares it.
    private static let listenBrainz = """
    {
      "schema": {
        "$schema": "http://json-schema.org/draft-07/schema#",
        "type": "object",
        "properties": {
          "token": {
            "type": "string",
            "writeOnly": true,
            "title": "User token",
            "description": "Your ListenBrainz user token, from https://listenbrainz.org/settings/."
          }
        },
        "required": ["token"]
      },
      "uiSchema": {
        "type": "VerticalLayout",
        "elements": [{"type": "Control", "scope": "#/properties/token"}]
      }
    }
    """

    /// The test server's fixture service as `GET /me/providers` answers it.
    private static let fixture = """
    {
      "schema": {
        "$schema": "http://json-schema.org/draft-07/schema#",
        "properties": {
          "token": {"title": "Token", "type": "string", "writeOnly": true}
        },
        "required": ["token"],
        "type": "object"
      },
      "uiSchema": {
        "elements": [{"scope": "#/properties/token", "type": "Control"}],
        "type": "VerticalLayout"
      }
    }
    """

    /// A schema with every kind of field, a nested property and a group.
    private static let everyKind = """
    {
      "schema": {
        "type": "object",
        "properties": {
          "host": {"type": "string", "title": "Host", "description": "The server's host."},
          "secret": {"type": "string", "writeOnly": true},
          "homepage": {"type": "string", "format": "uri"},
          "mode": {"type": "string", "enum": ["fast", "slow"]},
          "port": {"type": "integer", "minimum": 1, "maximum": 65535, "default": 8080},
          "ratio": {"type": "number", "minimum": 0},
          "enabled": {"type": "boolean"},
          "tags": {"type": "array", "items": {"type": "string"}},
          "blob": {"type": "object"},
          "nested": {
            "type": "object",
            "properties": {"port": {"type": "integer"}},
            "required": ["port"]
          }
        },
        "required": ["host", "enabled"]
      },
      "uiSchema": {
        "type": "VerticalLayout",
        "elements": [
          {
            "type": "Group",
            "label": "Account",
            "elements": [
              {"type": "Label", "text": "Fill in the account."},
              {
                "type": "HorizontalLayout",
                "elements": [
                  {"type": "Control", "scope": "#/properties/host", "label": "Host name"},
                  {"type": "Control", "scope": "#/properties/secret"}
                ]
              },
              {"type": "Control", "scope": "#/properties/homepage"},
              {"type": "Control", "scope": "#/properties/mode"},
              {"type": "Control", "scope": "#/properties/port"},
              {"type": "Control", "scope": "#/properties/ratio"},
              {"type": "Control", "scope": "#/properties/enabled"},
              {"type": "Control", "scope": "#/properties/tags"},
              {"type": "Control", "scope": "#/properties/blob"}
            ]
          },
          {
            "type": "Group",
            "label": "Server",
            "elements": [
              {"type": "Control", "scope": "#/properties/nested/properties/port"}
            ]
          }
        ]
      }
    }
    """

    /// A schema for the draft tests.
    private static let draftSchema = """
    {
      "type": "object",
      "properties": {
        "token": {"type": "string", "writeOnly": true, "title": "Token"},
        "region": {"type": "string"},
        "loud": {"type": "boolean"},
        "quality": {"type": "string", "default": "high"},
        "retries": {"type": "integer", "minimum": 0, "maximum": 10, "default": 3},
        "ratio": {"type": "number"},
        "tags": {"type": "array", "items": {"type": "string"}},
        "hidden": {"type": "object"}
      },
      "required": ["token", "loud", "quality"]
    }
    """

    /// The draft schema's form; the property `extra` is not in it.
    private static let draftUISchema = """
    {
      "type": "VerticalLayout",
      "elements": [
        {"type": "Control", "scope": "#/properties/token"},
        {"type": "Control", "scope": "#/properties/region"},
        {"type": "Control", "scope": "#/properties/loud"},
        {"type": "Control", "scope": "#/properties/quality"},
        {"type": "Control", "scope": "#/properties/retries"},
        {"type": "Control", "scope": "#/properties/ratio"},
        {"type": "Control", "scope": "#/properties/tags"},
        {"type": "Control", "scope": "#/properties/hidden"}
      ]
    }
    """

    /// Builds the draft form.
    ///
    /// - Returns: The form.
    private func draftForm() throws -> ServiceForm {
        let form = ServiceForm(
            schema: try json(Self.draftSchema),
            uiSchema: try json(Self.draftUISchema)
        )
        return try #require(form)
    }

    /// Looks up one field of a form by its path.
    ///
    /// - Parameters:
    ///   - form: The form.
    ///   - path: The property names to the field.
    /// - Returns: The field.
    private func field(_ form: ServiceForm, _ path: String...) throws -> ServiceForm.Field {
        try #require(form.fields.first { $0.path == path })
    }

    /// The ListenBrainz manifest's schema makes one required secret field with its description.
    @Test func listenBrainzForm() throws {
        let body = try json(Self.listenBrainz)
        let schema = try #require(body["schema"])
        let form = try #require(ServiceForm(schema: schema, uiSchema: body["uiSchema"]))
        #expect(form.groups.count == 1)
        #expect(form.groups.first?.label == nil)
        let token = try field(form, "token")
        #expect(token.label == "User token")
        #expect(token.kind == .secret)
        #expect(token.isRequired)
        #expect(token.description?.contains("listenbrainz.org/settings") == true)
    }

    /// The test server's fixture service makes one required secret field named Token.
    @Test func fixtureForm() throws {
        let body = try json(Self.fixture)
        let schema = try #require(body["schema"])
        let form = try #require(ServiceForm(schema: schema, uiSchema: body["uiSchema"]))
        let token = try field(form, "token")
        #expect(form.fields.count == 1)
        #expect(token.label == "Token")
        #expect(token.kind == .secret)
        #expect(token.isRequired)
    }

    /// Every kind of field keeps its kind, its bounds, its group and its label.
    @Test func everyKindAndGroup() throws {
        let body = try json(Self.everyKind)
        let schema = try #require(body["schema"])
        let form = try #require(ServiceForm(schema: schema, uiSchema: body["uiSchema"]))
        #expect(form.groups.map(\.label) == ["Account", "Server"])
        let account = try #require(form.groups.first)
        #expect(account.items.first == .label("Fill in the account."))

        let host = try field(form, "host")
        #expect(host.label == "Host name")
        #expect(host.kind == .text)
        #expect(host.description == "The server's host.")
        #expect(host.isRequired)
        #expect(try field(form, "secret").kind == .secret)
        #expect(try field(form, "homepage").kind == .url)
        #expect(try field(form, "mode").kind == .enumeration(options: [.string("fast"), .string("slow")]))
        #expect(try field(form, "port").kind == .integer(minimum: 1, maximum: 65535))
        #expect(try field(form, "port").defaultValue == .number(8080))
        #expect(try field(form, "ratio").kind == .number(minimum: 0, maximum: nil))
        #expect(try field(form, "enabled").kind == .toggle)
        #expect(try field(form, "enabled").isRequired)
        #expect(try field(form, "tags").kind == .stringList)
        #expect(try field(form, "blob").kind == .unsupported)
        let nested = try field(form, "nested", "port")
        #expect(nested.isRequired)
        #expect(nested.kind == .integer(minimum: nil, maximum: nil))
        #expect(nested.label == "port")
        #expect(nested.key == "nested/port")
    }

    /// Without a UI schema the form shows every property, the required ones first and then by name.
    @Test func missingUISchema() throws {
        let schema = try #require((try json(Self.everyKind))["schema"])
        let form = try #require(ServiceForm(schema: schema, uiSchema: nil))
        #expect(form.groups.count == 1)
        #expect(form.groups.first?.label == nil)
        #expect(form.fields.map(\.path) == [
            ["enabled"],
            ["host"],
            ["blob"],
            ["homepage"],
            ["mode"],
            ["nested"],
            ["port"],
            ["ratio"],
            ["secret"],
            ["tags"],
        ])
        #expect(form.fields.first { $0.path == ["blob"] }?.kind == .unsupported)
    }

    /// A stored configuration keeps its values the form cannot show, its sealed secret and its
    /// required switch, which is sent as it shows.
    @Test func unchangedValuesGoBack() throws {
        let form = try draftForm()
        let config = try json("""
        {"token":"[sealed]","extra":{"x":1},"hidden":{"a":1},"region":"eu","tags":["a","b"]}
        """)
        let draft = ServiceDraft(form: form, config: try #require(config.object), isLinked: true)
        #expect(!draft.isChanged)
        #expect(!draft.canSave, "a linked service with nothing changed could be saved")
        #expect(draft.config == [
            "token": .string("[sealed]"),
            "extra": .object(["x": .number(1)]),
            "hidden": .object(["a": .number(1)]),
            "region": .string("eu"),
            "tags": .array([.string("a"), .string("b")]),
            "loud": .bool(false),
        ])
    }

    /// A stored secret shows empty, typing replaces it and emptying it keeps the stored one.
    @Test func secretKeptReplacedAndRestored() throws {
        let form = try draftForm()
        let draftConfig: [String: JSONValue] = try #require(try json("""
        {"token":"[sealed]"}
        """).object)
        var draft = ServiceDraft(form: form, config: draftConfig, isLinked: true)
        let token = try field(form, "token")
        #expect(draft.text(for: token).isEmpty)
        #expect(draft.hasStoredValue(token))

        draft.setText("new-token", for: token)
        #expect(draft.isChanged(token))
        #expect(draft.config["token"] == .string("new-token"))

        draft.setText("", for: token)
        #expect(!draft.isChanged(token), "emptying the secret marked it changed")
        #expect(draft.config["token"] == .string("[sealed]"), "the stored secret was lost")
    }

    /// A required field with a default counts as a value, and an emptied optional field is left out.
    @Test func defaultsAndEmptiedFields() throws {
        let form = try draftForm()
        var draft = ServiceDraft(form: form, config: ["region": .string("eu")], isLinked: false)
        let quality = try field(form, "quality")
        #expect(draft.text(for: quality) == "high")
        #expect(!draft.isChanged(quality))
        draft.setText("high", for: quality)
        #expect(!draft.isChanged(quality), "typing the default marked the field changed")

        let token = try field(form, "token")
        draft.setText("a-token", for: token)
        #expect(draft.canSave, "an unlinked service with its required fields filled could not be saved")

        let region = try field(form, "region")
        draft.setText("", for: region)
        #expect(!draft.config.keys.contains("region"), "an emptied optional field was sent")
    }

    /// An unlinked service with optional fields only can connect at once, while a linked one cannot.
    @Test func optionalFieldsOnly() throws {
        let schema = try json("""
        {"type":"object","properties":{"region":{"type":"string"}}}
        """)
        let form = try #require(ServiceForm(schema: schema, uiSchema: nil))
        let unlinked = ServiceDraft(form: form, config: [:], isLinked: false)
        #expect(unlinked.canSave)
        #expect(unlinked.config.isEmpty)
        let linked = ServiceDraft(form: form, config: [:], isLinked: true)
        #expect(!linked.canSave)
    }

    /// Numbers must parse and lie within their bounds, and whole numbers go out without a fraction.
    @Test func numbersAndBounds() throws {
        let form = try draftForm()
        var draft = ServiceDraft(form: form, config: [:], isLinked: false)
        let retries = try field(form, "retries")
        let token = try field(form, "token")
        draft.setText("a-token", for: token)
        #expect(draft.canSave)

        draft.setText("11", for: retries)
        #expect(!draft.canSave, "a number over its maximum could be saved")
        draft.setText("abc", for: retries)
        #expect(!draft.canSave, "a value that is not a number could be saved")
        draft.setText("5", for: retries)
        #expect(draft.canSave)
        #expect(draft.config["retries"] == .number(5))

        let data = try JSONEncoder().encode(JSONValue.object(draft.config))
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text.contains("\"retries\":5"))
        #expect(!text.contains("5.0"), "a whole number went out as 5.0")
    }

    /// A control after a group is not inside the group's section.
    @Test func controlAfterAGroupStaysOutsideIt() throws {
        let schema = try json("""
        {"type":"object","properties":{"a":{"type":"string"},"b":{"type":"string"},"c":{"type":"string"}}}
        """)
        let uiSchema = try json("""
        {"type":"VerticalLayout","elements":[\
        {"type":"Group","label":"Grouped","elements":[{"type":"Control","scope":"#/properties/a"}]},\
        {"type":"Control","scope":"#/properties/b"},\
        {"type":"Control","scope":"#/properties/c"}]}
        """)
        let form = try #require(ServiceForm(schema: schema, uiSchema: uiSchema))
        #expect(form.groups.map(\.label) == ["Grouped", nil])
        #expect(form.groups.first?.items.count == 1)
        #expect(form.groups.last?.items.count == 2)
    }

    /// A UI schema of JSON null generates the form from the schema.
    @Test func nullUISchemaGeneratesTheForm() throws {
        let schema = try json("""
        {"type":"object","properties":{"token":{"type":"string","writeOnly":true,"title":"Token"}},\
        "required":["token"]}
        """)
        let form = try #require(ServiceForm(schema: schema, uiSchema: .null))
        #expect(form.fields.map(\.label) == ["Token"])
    }

    /// A default of a nested field is sent when its parent object is missing.
    @Test func nestedDefaultSentWhenParentIsMissing() throws {
        let schema = try json("""
        {"type":"object","properties":{\
        "server":{"type":"object","properties":{"port":{"type":"integer","default":8080}},\
        "required":["port"]}},"required":["server"]}
        """)
        let uiSchema = try json("""
        {"type":"VerticalLayout","elements":[\
        {"type":"Control","scope":"#/properties/server/properties/port"}]}
        """)
        let form = try #require(ServiceForm(schema: schema, uiSchema: uiSchema))
        let draft = ServiceDraft(form: form, config: [:], isLinked: false)
        #expect(draft.canSave)
        #expect(draft.config["server"] == .object(["port": .number(8080)]))
    }

    /// A schedule reads its time, its allowed frequencies and its precision, and writes its time back.
    @Test func scheduleTimes() throws {
        let hourly = try #require(PlaylistSchedule(json: try json("""
        {"frequency":"hourly","time":null,"allowedFrequencies":["hourly","daily"],"timePrecision":"hour"}
        """)))
        #expect(hourly.frequency == .hourly)
        #expect(hourly.hour == 4)
        #expect(hourly.minute == 0)
        #expect(hourly.allowed == [.hourly, .daily])
        #expect(!hourly.picksMinute)
        #expect(PlaylistSchedule.timeText(frequency: .hourly, hour: 4, minute: 0) == nil)

        let morning = try #require(PlaylistSchedule(json: try json("""
        {"frequency":"daily","time":"04:00","allowedFrequencies":["daily"],"timePrecision":"hour"}
        """)))
        #expect(morning.hour == 4)
        #expect(morning.minute == 0)
        #expect(PlaylistSchedule.timeText(frequency: .daily, hour: 6, minute: 0) == "06:00")

        let night = try #require(PlaylistSchedule(json: try json("""
        {"frequency":"weekly","time":"23:59","allowedFrequencies":["weekly"],"timePrecision":"minute"}
        """)))
        #expect(night.hour == 23)
        #expect(night.minute == 59)
        #expect(night.picksMinute)
        #expect(PlaylistSchedule.timeText(frequency: .weekly, hour: 23, minute: 59) == "23:59")

        #expect(PlaylistSchedule(json: try json("""
        {"frequency":"sometimes","time":"04:00","allowedFrequencies":[],"timePrecision":"hour"}
        """)) == nil)
    }
}

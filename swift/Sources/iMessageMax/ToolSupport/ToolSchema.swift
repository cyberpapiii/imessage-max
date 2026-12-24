import Foundation
import MCP

struct SchemaType {
    private let _toValue: () -> Value

    private init(_ toValue: @escaping () -> Value) {
        self._toValue = toValue
    }

    func toValue() -> Value {
        _toValue()
    }

    static func string(description: String, enumValues: [String]? = nil) -> SchemaType {
        SchemaType {
            var obj: [String: Value] = [
                "type": "string",
                "description": .string(description),
            ]
            if let vals = enumValues {
                obj["enum"] = .array(vals.map { .string($0) })
            }
            return .object(obj)
        }
    }

    static var receipts: SchemaType {
        boolean(description: "Include available delivered, delivered_at and read_at for outgoing direct iMessages. Missing means unknown, not unread: Messages often records read_at on only some of several messages read together, so a later message's read_at usually means the earlier ones were seen. Default false.")
    }

    static var detail: SchemaType { string(description: "Minimal skips enrichment. Default standard.", enumValues: ResponseDetail.allCases.map(\.rawValue)) }

    static func bounded(_ argument: IntArgument) -> SchemaType {
        SchemaType {
            .object(["type": "integer", "minimum": .int(argument.range.lowerBound),
                     "maximum": .int(argument.range.upperBound), "default": .int(argument.defaultValue)])
        }
    }

    static func integer(description: String) -> SchemaType {
        SchemaType {
            .object([
                "type": "integer",
                "description": .string(description),
            ])
        }
    }

    static func boolean(description: String) -> SchemaType {
        SchemaType {
            .object([
                "type": "boolean",
                "description": .string(description),
            ])
        }
    }

    static func array(description: String, items: SchemaType) -> SchemaType {
        SchemaType {
            .object([
                "type": "array",
                "description": .string(description),
                "items": items.toValue(),
            ])
        }
    }
}

enum InputSchema {
    static func object(
        properties: [String: SchemaType],
        required: [String] = [],
        constraints: [Value] = []
    ) -> Value {
        var propsValue: [String: Value] = [:]
        for (key, schemaType) in properties {
            propsValue[key] = schemaType.toValue()
        }

        var schema: [String: Value] = [
            "type": "object",
            "properties": .object(propsValue),
        ]

        if !constraints.isEmpty { schema["allOf"] = .array(constraints) }
        if !required.isEmpty {
            schema["required"] = .array(required.map { .string($0) })
        }

        return .object(schema)
    }
}

enum ResponseDetail: String, CaseIterable {
    case standard, minimal

    static func read(_ args: [String: Value]?) throws -> Self {
        guard let raw = args?["detail"], !raw.isNull else { return .standard }
        guard let name = raw.stringValue, let detail = Self(rawValue: name) else {
            throw ToolFailure("invalid_detail", "Use standard or minimal for detail")
        }
        return detail
    }
}

enum OutputSchema {
    /// `fields` are always in the reply; `optional` ones may be. `choices`
    /// lists the values of a field that has a fixed set.
    static func object(_ fields: [String: String], optional: [String: String] = [:],
                       choices: [String: [String]] = [:]) -> Value {
        let properties = fields.merging(optional) { type, _ in type }.mapValues { type -> Value in
            if type == "array" { return ["type": "array", "items": ["type": "object"]] }
            return ["type": .string(type)]
        }
        let enums = choices.mapValues { Value.object(["type": "string", "enum": .array($0.map(Value.string))]) }
        return ["type": "object", "required": .array(fields.keys.sorted().map(Value.string)),
                "properties": .object(properties.merging(enums) { _, choice in choice })]
    }

    static let object: Value = .object([
        "type": .string("object"),
    ])
}

extension Tool.Content {
    static func plainText(_ text: String) -> Self {
        .text(text)
    }

    static func plainImage(data: Data, mimeType: String) -> Self {
        .image(data, mimeType: mimeType)
    }
}

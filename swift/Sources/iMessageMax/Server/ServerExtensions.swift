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

    static var detail: SchemaType { string(description: "Minimal skips enrichment. Default standard.", enumValues: ["standard", "minimal"]) }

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

enum ResponseDetail: String {
    case standard, minimal

    static func read(_ args: [String: Value]?) throws -> Self {
        guard let raw = args?["detail"] else { return .standard }
        guard let name = raw.stringValue, let detail = Self(rawValue: name) else {
            throw ToolFailure("invalid_detail", "Use standard or minimal for detail")
        }
        return detail
    }
}

enum OutputSchema {
    private static func schema(_ fields: [String: String], optional: [String: String] = [:],
                               choices: [String: [String]] = [:]) -> Value {
        let properties = fields.merging(optional) { type, _ in type }.mapValues { type -> Value in
            if type == "array" { return ["type": "array", "items": ["type": "object"]] }
            return ["type": .string(type)]
        }
        let enums = choices.mapValues { Value.object(["type": "string", "enum": .array($0.map(Value.string))]) }
        return ["type": "object", "required": .array(fields.keys.sorted().map(Value.string)),
                "properties": .object(properties.merging(enums) { _, choice in choice })]
    }

    static let history = schema(["chat": "object", "people": "object", "messages": "array",
                                 "sessions": "array", "more": "boolean"], optional: ["cursor": "string"])
    static let search = schema(["total": "integer", "more": "boolean"],
                               optional: ["results": "array", "chats": "array", "cursor": "string",
                                          "partial": "boolean", "filtered_hidden_incomplete": "boolean"])
    static let send = schema(["status": "string", "disposition": "string", "retry_safe": "boolean"],
                             choices: ["status": SendStatus.allCases.map(\.rawValue),
                                       "disposition": DeliveryDisposition.allCases.map(\.rawValue)])
    static let diagnose = schema(["version": "string", "process_id": "integer", "status": "string",
                                  "database": "object", "contacts": "object", "capabilities": "object"])

    static func inbox(wait: Bool) -> Value {
        var fields = ["messages": "array", "next_rowid": "integer", "has_more": "boolean",
                      "current_rowid": "integer", "since_rowid": "integer", "stalled": "boolean"]
        if wait { fields["status"] = "string" }
        return schema(fields, optional: ["cursor_reset": "boolean"],
                      choices: wait ? ["status": ["messages", "timeout", "stopping"]] : [:])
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

extension Server {
    func registerToolHandlers(_ catalog: ToolCatalog) async {
        self.setHandler(for: ListTools.self) { _, _ in
            ListTools.Result(tools: catalog.tools)
        }

        self.setHandler(for: CallTool.self) { params, _ in
            switch await ToolCallDispatch.execute(name: params.name, arguments: params.arguments, lane: .legacyStdio, catalog: catalog) {
            case .unknownTool:
                throw ToolCallDispatch.unknownToolError(params.name)
            case .completed(let content, isError: true):
                return CallTool.Result(content: content, isError: true)
            case .completed(let content, isError: false):
                return CallTool.Result(
                    content: content,
                    structuredContent: ToolCallDispatch.structuredContent(from: content).flatMap(Self.structuredValue(from:))
                )
            }
        }
    }

    /// The cases follow the same order as `Value.init(from:)`. Booleans come
    /// before numbers, and integers come before doubles. JSONSerialization
    /// flags which kind of number the text held, the same distinction the
    /// decoder makes by trying `Int` first. Data URLs remain strings on the wire.
    nonisolated static func structuredValue(from object: Any) -> Value? {
        switch object {
        case is NSNull:
            return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            if CFNumberIsFloatType(number) {
                return .double(number.doubleValue)
            }
            guard let int = Int(exactly: number) else {
                return .double(number.doubleValue)
            }
            return .int(int)
        case let string as String:
            return .string(string)
        case let array as [Any]:
            var values: [Value] = []
            values.reserveCapacity(array.count)
            for element in array {
                guard let value = structuredValue(from: element) else { return nil }
                values.append(value)
            }
            return .array(values)
        case let dictionary as [String: Any]:
            var values: [String: Value] = [:]
            values.reserveCapacity(dictionary.count)
            for (key, element) in dictionary {
                guard let value = structuredValue(from: element) else { return nil }
                values[key] = value
            }
            return .object(values)
        default:
            return nil
        }
    }
}

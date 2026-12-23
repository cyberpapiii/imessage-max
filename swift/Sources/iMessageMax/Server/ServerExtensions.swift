import Foundation
import MCP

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

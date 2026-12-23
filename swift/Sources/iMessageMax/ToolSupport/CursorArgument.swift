import MCP

/// Reads a cursor argument. A cursor the tool did not make is an error,
/// because starting over would hand the client the first page again.
enum CursorArgument {
    static func text(_ arguments: [String: Value]?, tool: String) throws -> String? {
        guard let value = arguments?["cursor"], !value.isNull else { return nil }
        guard let text = value.stringValue else { throw ToolFailure.invalidCursor(tool: tool) }
        return text
    }

    static func timeline(_ text: String?, tool: String) throws -> TimelineCursor? {
        try text.map { text in
            guard let cursor = TimelineCursor.decode(text) else { throw ToolFailure.invalidCursor(tool: tool) }
            return cursor
        }
    }
}

extension ToolFailure {
    static func invalidCursor(tool: String) -> ToolFailure {
        ToolFailure("invalid_cursor", "Use the cursor returned by \(tool)")
    }
}

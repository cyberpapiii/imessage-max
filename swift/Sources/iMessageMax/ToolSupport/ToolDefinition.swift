import Foundation
import MCP

typealias ToolHandler = @Sendable ([String: Value]?) async throws -> [Tool.Content]

struct ToolDefinition: Sendable {
    let tool: Tool
    let gate: WorkGate?
    let handler: ToolHandler

    init(
        name: String,
        description: String,
        inputSchema: Value,
        outputSchema: Value? = nil,
        gate: WorkGate? = nil,
        annotations: Tool.Annotations = .init(),
        handler: @escaping ToolHandler
    ) {
        self.tool = Tool(
            name: name,
            description: description,
            inputSchema: inputSchema,
            title: annotations.title,
            annotations: annotations,
            outputSchema: outputSchema,
            icons: IconMetadata.toolIcons
        )
        self.gate = gate
        self.handler = handler
    }
}

import Foundation
import MCP

struct ListAttachmentsResponse: Codable {
    let messages: [SharedMessageItem]
    let total: Int
    let more: Bool
    let cursor: String?
}

final class ListAttachments {
    static let limit = IntArgument(name: "limit", defaultValue: 50, range: 1...100)

    private let db: Database
    private let resolver: ContactResolver

    init(db: Database, resolver: ContactResolver) {
        self.db = db
        self.resolver = resolver
    }

    static func definition(db: Database, resolver: ContactResolver) -> ToolDefinition {
        let inputSchema: Value = .object([
            "type": "object",
            "properties": .object([
                "chat_id": .object([
                    "type": "string",
                    "description": "Filter to specific chat (e.g., \"chat123\")",
                ]),
                "from_person": .object([
                    "type": "string",
                    "description": "Filter by sender (or \"me\")",
                ]),
                "type": .object([
                    "type": "string",
                    "description": "Filter by type",
                    "enum": ChoiceArgument.schema(AttachmentType.filterNames),
                ]),
                "since": .object([
                    "type": "string",
                    "description": "Lower time bound: \(AppleTime.boundFormats)",
                ]),
                "before": .object([
                    "type": "string",
                    "description": "Upper time bound, in the same forms as since",
                ]),
                "limit": .object([
                    "type": "integer",
                    "description": "Maximum results to return (\(Self.limit.defaultAndMax))",
                ]),
                "sort": .object([
                    "type": "string",
                    "description": "Sort order",
                    "enum": ChoiceArgument.schema(AttachmentSort.self),
                ]),
                "cursor": .object([
                    "type": "string",
                    "description": "Pagination cursor from a previous list_attachments response (date sorts only)",
                ]),
            ]),
            "additionalProperties": false,
        ])

        return ToolDefinition(
            name: "list_attachments",
            description: "Browse shared items, grouped by message. Returns chat ids for follow-up tool calls and chat names for user-facing summaries. When you explain results to the user, refer to chats by name, not by id. Use it to find the message that contains photos, videos, audio, PDFs, or documents before you fetch a specific attachment.",
            inputSchema: inputSchema,
            outputSchema: OutputSchema.object,
            annotations: Tool.Annotations(
                title: "List Attachments",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let chatId = arguments?["chat_id"]?.stringValue
            let fromPerson = arguments?["from_person"]?.stringValue
            let type = try AttachmentType.readFilter(arguments)
            let since = try AppleTime.bound(arguments, "since")
            let before = try AppleTime.bound(arguments, "before")
            let limit = Self.limit.read(arguments)
            let sort: AttachmentSort = try ChoiceArgument.read(arguments, "sort") ?? .recentFirst
            let cursor = try CursorArgument.text(arguments, tool: "list_attachments")

            let tool = ListAttachments(db: db, resolver: resolver)
            let result = try await tool.execute(
                chatId: chatId,
                fromPerson: fromPerson,
                type: type,
                since: since,
                before: before,
                limit: limit,
                sort: sort,
                cursor: cursor
            )

            return [.plainText(try FormatUtils.encodeJSON(result))]
        }
    }

    func execute(
        chatId: String? = nil,
        fromPerson: String? = nil,
        type: AttachmentType? = nil,
        since: Int64? = nil,
        before: Int64? = nil,
        limit: Int = ListAttachments.limit.defaultValue,
        sort: AttachmentSort = .recentFirst,
        cursor: String? = nil
    ) async throws -> ListAttachmentsResponse {
        let effectiveLimit = Self.limit.clamp(limit)

        let numericChatId = try chatId.map { try ChatIdentifier.resolve($0, db: db) }

        let timelineCursor = try CursorArgument.timeline(cursor, tool: "list_attachments")
        guard timelineCursor == nil || sort.hasPages else {
            throw ToolFailure("invalid_cursor", "\(sort.rawValue) returns one page. Raise limit, or narrow the filters.")
        }
        let (sharedMessages, hasMore, nextCursor) = try await SharedMessages.page(
            db: db,
            resolver: resolver,
            chatId: numericChatId,
            sender: await SenderFilter.resolve(fromPerson, resolver: resolver),
            typeFilter: type,
            since: since,
            before: before,
            limit: effectiveLimit,
            sort: sort,
            cursor: timelineCursor
        )

        return ListAttachmentsResponse(
            messages: sharedMessages,
            total: sharedMessages.count,
            more: hasMore,
            cursor: nextCursor
        )
    }
}

import Foundation
import MCP

enum SearchFormat: String {
    case flat = "flat"
    case groupedByChat = "grouped_by_chat"
}

struct SearchResult: Codable {
    let id: String
    let chat: ChatReference
    let from: String
    let excerpt: String
    let ago: String?
    let ts: String?
    var contextBefore: [ContextMessage]?
    var contextAfter: [ContextMessage]?
    let reactions: [String]?
    let replyTo: String?
    let replyCount: Int?
    let edited: Bool?
    let unsent: Bool?

    enum CodingKeys: String, CodingKey {
        case id, chat, from, excerpt, ago, ts
        case contextBefore = "context_before"
        case contextAfter = "context_after"
        case reactions
        case replyTo = "reply_to"
        case replyCount = "reply_count"
        case edited, unsent
    }
}

struct SearchGroupedChat: Codable {
    let id: String
    let name: String
    let group: Bool?
    let participantCount: Int
    let participantsPreview: [String]
    let matchCount: Int
    let firstMatch: String?
    let lastMatch: String?
    let results: [SearchSampleMessage]

    enum CodingKeys: String, CodingKey {
        case id, name, group
        case participantCount = "participant_count"
        case participantsPreview = "participants_preview"
        case matchCount = "match_count"
        case firstMatch = "first_match"
        case lastMatch = "last_match"
        case results
    }
}

struct SearchSampleMessage: Codable {
    let id: String
    let from: String
    let excerpt: String
    let ts: String?
}

/// Where a search stopped when its time budget ran out before it filled
/// the page. `searchedTo` is the timestamp of the last message it checked;
/// the cursor goes on from there.
struct SearchScanStop: Equatable {
    let searchedTo: String?
}

struct SearchFlatResponse: Codable {
    let results: [SearchResult]
    let total: Int
    let more: Bool
    let cursor: String?
    let filteredHidden: Int?
    var countIncomplete: Bool? = nil
    var partial: Bool? = nil
    var searchedTo: String? = nil

    enum CodingKeys: String, CodingKey {
        case results, total, more, cursor, partial
        case filteredHidden = "filtered_hidden"
        case countIncomplete = "filtered_hidden_incomplete"
        case searchedTo = "searched_to"
    }
}

struct SearchGroupedResponse: Codable {
    let chats: [SearchGroupedChat]
    let total: Int
    let chatCount: Int
    let query: String?
    let more: Bool
    let cursor: String?
    let filteredHidden: Int?
    var countIncomplete: Bool? = nil
    var partial: Bool? = nil
    var searchedTo: String? = nil

    enum CodingKeys: String, CodingKey {
        case chats, total, query, more, cursor, partial
        case chatCount = "chat_count"
        case filteredHidden = "filtered_hidden"
        case countIncomplete = "filtered_hidden_incomplete"
        case searchedTo = "searched_to"
    }
}

enum SearchTool {
    static let limit = IntArgument(name: "limit", defaultValue: 20, range: 1...100)
    /// How long one call may keep paging through rows that fail the Swift
    /// check before it answers with what it has and a cursor.
    static let scanBudget: Duration = .seconds(3)

    static func definition(db: Database, resolver: ContactResolver) -> ToolDefinition {
        let inputSchema: Value = .object([
            "type": "object",
            "properties": .object([
                "detail": SchemaType.detail.toValue(),
                "query": .object([
                    "type": "string",
                    "description": "Text to search for (optional if you provide filters)"
                ]),
                "from_person": .object([
                    "type": "string",
                    "description": "Only messages from this person (or \"me\")"
                ]),
                "in_chat": .object([
                    "type": "string",
                    "description": "Chat ID to search within (e.g., \"chat123\")"
                ]),
                "is_group": .object([
                    "type": "boolean",
                    "description": "true for groups only, false for DMs only"
                ]),
                "include_filtered": .object([
                    "type": "boolean",
                    "description": "Include chats Messages.app has filtered as junk or unknown senders (default false)",
                ]),
                "has": .object([
                    "type": "string",
                    "description": "Content type filter",
                    "enum": ["link", "image", "video", "attachment"]
                ]),
                "since": .object([
                    "type": "string",
                    "description": "Lower time bound: \(AppleTime.boundFormats)"
                ]),
                "match_all": .object([
                    "type": "boolean",
                    "description": "If true, require ALL words to match. If false (default), match ANY word.",
                    "default": .bool(false)
                ]),
                "fuzzy": .object([
                    "type": "boolean",
                    "description": "Match despite typos (allows 1-2 character differences). Use it to find messages that contain typos.",
                    "default": .bool(false)
                ]),
                "before": .object([
                    "type": "string",
                    "description": "Upper time bound, in the same forms as since"
                ]),
                "cursor": .object([
                    "type": "string",
                    "description": "Pagination cursor from a previous search response"
                ]),
                "limit": .object([
                    "type": "integer",
                    "description": "Maximum results to return (\(limit.defaultAndMax))",
                    "minimum": .int(limit.range.lowerBound), "maximum": .int(limit.range.upperBound),
                    "default": .int(limit.defaultValue)
                ]),
                "sort": .object([
                    "type": "string",
                    "description": "Sort order",
                    "enum": ["recent_first", "oldest_first"],
                    "default": "recent_first"
                ]),
                "format": .object([
                    "type": "string",
                    "description": "Response format",
                    "enum": ["flat", "grouped_by_chat"],
                    "default": "flat"
                ]),
                "include_context": .object([
                    "type": "boolean",
                    "description": "Include the messages before and after each result",
                    "default": false
                ]),
                "unanswered": .object([
                    "type": "boolean",
                    "description": "Only return messages from me that didn't receive a reply",
                    "default": false
                ]),
                "unanswered_hours": .object([
                    "type": "integer",
                    "description": "Window in hours to check for replies (default \(IntArgument.unansweredHours.defaultValue))",
                    "default": .int(IntArgument.unansweredHours.defaultValue)
                ])
            ]),
            "additionalProperties": false
        ])

        return ToolDefinition(
            name: "search",
            description: """
                Find messages across chats by topic or filters. Show people chat names and use ids for follow-up calls.
                Words match any by default. Use match_all for all words or fuzzy for typos.
                On partial results, searched_to marks progress. Continue with cursor while more is true.
                If filtered_hidden_incomplete is true, the hidden count is unavailable or incomplete.
                """,
            inputSchema: inputSchema,
            outputSchema: OutputSchema.object(
                ["total": "integer", "more": "boolean"],
                optional: ["results": "array", "chats": "array", "cursor": "string",
                           "partial": "boolean", "filtered_hidden_incomplete": "boolean"]),
            gate: .searches,
            annotations: Tool.Annotations(
                title: "Search Messages",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let minimal = try ResponseDetail.read(arguments) == .minimal
            let query = arguments?["query"]?.stringValue
            let fromPerson = arguments?["from_person"]?.stringValue
            let inChat = arguments?["in_chat"]?.stringValue
            let isGroup = arguments?["is_group"]?.boolValue
            let includeFiltered = arguments?["include_filtered"]?.boolValue ?? false
            let has = arguments?["has"]?.stringValue
            let since = try AppleTime.checkedBound(arguments?["since"]?.stringValue, name: "since")
            let before = try AppleTime.checkedBound(arguments?["before"]?.stringValue, name: "before")
            let cursor = arguments?["cursor"]?.stringValue
            let limit = Self.limit.read(arguments)
            let sort = arguments?["sort"]?.stringValue ?? "recent_first"
            let format = arguments?["format"]?.stringValue ?? "flat"
            let includeContext = arguments?["include_context"]?.boolValue ?? false
            let unanswered = arguments?["unanswered"]?.boolValue ?? false
            let unansweredHours = IntArgument.unansweredHours.read(arguments)
            let matchAll = arguments?["match_all"]?.boolValue ?? false
            let fuzzy = arguments?["fuzzy"]?.boolValue ?? false

            let result = try await execute(
                query: query,
                fromPerson: fromPerson,
                inChat: inChat,
                isGroup: isGroup,
                has: has,
                since: since,
                before: before,
                cursor: cursor,
                limit: limit,
                sort: sort,
                format: format,
                includeContext: includeContext,
                minimal: minimal,
                unanswered: unanswered,
                unansweredHours: unansweredHours,
                matchAll: matchAll,
                fuzzy: fuzzy,
                includeFiltered: includeFiltered,
                db: db,
                resolver: resolver
            )

            return [.plainText(result)]
        }
    }

    static func execute(
        query: String? = nil,
        fromPerson: String? = nil,
        inChat: String? = nil,
        isGroup: Bool? = nil,
        has: String? = nil,
        since: String? = nil,
        before: String? = nil,
        cursor: String? = nil,
        limit: Int = SearchTool.limit.defaultValue,
        sort: String = "recent_first",
        format: String = "flat",
        includeContext: Bool = false,
        minimal: Bool = false,
        unanswered: Bool = false,
        unansweredHours: Int = IntArgument.unansweredHours.defaultValue,
        matchAll: Bool = false,
        fuzzy: Bool = false,
        includeFiltered: Bool = false,
        scanBudget: Duration = SearchTool.scanBudget,
        db: Database,
        resolver: ContactResolver
    ) async throws -> String {
        let hasFilter = fromPerson != nil || inChat != nil || isGroup != nil ||
                        has != nil || since != nil || before != nil || unanswered
        let words = SearchWords(query, matchAll: matchAll, fuzzy: fuzzy)
        let hasQuery = words?.hasTerms == true

        if !hasQuery && !hasFilter {
            throw ToolFailure("invalid_query", "Provide a query or at least one filter")
        }

        let clampedLimit = Self.limit.clamp(limit)
        let clampedUnansweredHours = IntArgument.unansweredHours.clamp(unansweredHours)
        let sortOrder = TimelineOrder(rawValue: sort) ?? .recentFirst
        let responseFormat = SearchFormat(rawValue: format) ?? .flat

        let senderFilter = await SenderFilter.resolve(fromPerson, resolver: resolver)
        let chatFilter = try inChat.map { try ChatIdentifier.resolve($0, db: db) }

        let filters = SearchFilters(
            words: words, sender: senderFilter, isGroup: isGroup, has: has,
            since: since.flatMap { AppleTime.parse($0) }, before: before.flatMap { AppleTime.parse($0) },
            unansweredHours: unanswered ? clampedUnansweredHours : nil
        )
        let scope = ChatScope(named: chatFilter, includeFiltered: includeFiltered)
        let scan = SearchScan(db: db, schema: try db.schema(), filters: filters, sort: sortOrder, pageSize: clampedLimit)
        let deadline = ContinuousClock.now + scanBudget
        let (rows, nextCursor, stop) = try scan.results(
            scope: scope, cursor: cursor.flatMap(TimelineCursor.decode), deadline: deadline
        )
        let filteredHidden: Int?
        var countIncomplete = false
        do {
            filteredHidden = try scope.filteredHidden(firstPage: cursor == nil) {
                try Database.$deadline.withValue(deadline) {
                    try scan.hiddenChatCount(until: deadline)
                }
            }
        } catch is Database.DeadlineExceeded {
            filteredHidden = nil
            countIncomplete = true
        }

        if responseFormat == .groupedByChat {
            return try await buildGroupedResponse(
                db: db,
                rows: rows,
                query: query,
                words: words,
                nextCursor: nextCursor,
                resolver: resolver,
                filteredHidden: filteredHidden,
                countIncomplete: countIncomplete, stop: stop
            )
        } else {
            return try await buildFlatResponse(
                db: db,
                rows: rows,
                words: words,
                nextCursor: nextCursor,
                includeContext: includeContext,
                minimal: minimal,
                resolver: resolver,
                filteredHidden: filteredHidden,
                countIncomplete: countIncomplete, stop: stop
            )
        }
    }

}

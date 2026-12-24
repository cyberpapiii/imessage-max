import Foundation
import MCP

enum SearchFormat: String, CaseIterable {
    case flat = "flat"
    case groupedByChat = "grouped_by_chat"
}

struct SearchResult: Codable {
    let id: String
    let chat: ChatReference
    let from: String
    let excerpt: String
    let matchedIn: [String]?
    let linkURL: String?
    let ago: String?
    let ts: String?
    var contextBefore: [ContextMessage]?
    var contextAfter: [ContextMessage]?
    let reactions: [String]?
    let attachmentReactions: [String: [String]]?
    let replyTo: String?
    let replyToAttachment: String?
    let effect: String?
    let subject: String?
    let linkTitle: String?
    let mentionsMe: Bool?
    let replyCount: Int?
    let delivered: Bool?
    let deliveredAt: String?
    let readAt: String?
    let edited: Bool?
    let unsent: Bool?

    enum CodingKeys: String, CodingKey {
        case id, chat, from, excerpt, ago, ts
        case matchedIn = "matched_in"
        case linkURL = "link_url"
        case contextBefore = "context_before"
        case contextAfter = "context_after"
        case reactions
        case attachmentReactions = "attachment_reactions"
        case replyTo = "reply_to"
        case replyToAttachment = "reply_to_attachment"
        case effect, subject
        case linkTitle = "link_title"
        case mentionsMe = "mentions_me"
        case replyCount = "reply_count"
        case delivered
        case deliveredAt = "delivered_at"
        case readAt = "read_at"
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
    let matchedIn: [String]?
    let linkURL: String?
    let ts: String?
    let linkTitle: String?
    let mentionsMe: Bool?

    enum CodingKeys: String, CodingKey {
        case id, from, excerpt, ts
        case matchedIn = "matched_in"
        case linkURL = "link_url"
        case linkTitle = "link_title"
        case mentionsMe = "mentions_me"
    }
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
                    "enum": ChoiceArgument.schema(ContentKind.self)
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
                    "enum": ChoiceArgument.schema(TimelineOrder.self),
                    "default": "recent_first"
                ]),
                "format": .object([
                    "type": "string",
                    "description": "Response format",
                    "enum": ChoiceArgument.schema(SearchFormat.self),
                    "default": "flat"
                ]),
                "mentions_me": SchemaType.boolean(description: "Only incoming messages explicitly tagging the receiving address").toValue(),
                "include_receipts": SchemaType.receipts.toValue(),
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
                Search includes saved link titles, summaries and voice transcripts. matched_in identifies non-body matches.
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
            let has = try ContentKind.read(arguments)
            let since = try AppleTime.bound(arguments, "since")
            let before = try AppleTime.bound(arguments, "before")
            let cursor = try CursorArgument.text(arguments, tool: "search")
            let limit = Self.limit.read(arguments)
            let sort: TimelineOrder = try ChoiceArgument.read(arguments, "sort") ?? .recentFirst
            let format: SearchFormat = try ChoiceArgument.read(arguments, "format") ?? .flat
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
                mentionsMe: arguments?["mentions_me"]?.boolValue ?? false,
                includeReceipts: arguments?["include_receipts"]?.boolValue ?? false,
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
        has: ContentKind? = nil,
        since: Int64? = nil,
        before: Int64? = nil,
        cursor: String? = nil,
        limit: Int = SearchTool.limit.defaultValue,
        sort: TimelineOrder = .recentFirst,
        format: SearchFormat = .flat,
        includeContext: Bool = false,
        minimal: Bool = false,
        mentionsMe: Bool = false,
        includeReceipts: Bool = false,
        unanswered: Bool = false,
        unansweredHours: Int = IntArgument.unansweredHours.defaultValue,
        matchAll: Bool = false,
        fuzzy: Bool = false,
        includeFiltered: Bool = false,
        scanBudget: Duration = ScanBudget.perCall,
        db: Database,
        resolver: ContactResolver
    ) async throws -> String {
        let hasFilter = mentionsMe || fromPerson != nil || inChat != nil || isGroup != nil ||
                        has != nil || since != nil || before != nil || unanswered
        let words = SearchWords(query, matchAll: matchAll, fuzzy: fuzzy)
        let hasQuery = words?.hasTerms == true

        if !hasQuery && !hasFilter {
            throw ToolFailure("invalid_query", "Provide a query or at least one filter")
        }

        let clampedLimit = Self.limit.clamp(limit)
        let clampedUnansweredHours = IntArgument.unansweredHours.clamp(unansweredHours)
        let resumeAt = try CursorArgument.timeline(cursor, tool: "search")

        let senderFilter = await SenderFilter.resolve(fromPerson, resolver: resolver)
        let chatFilter = try inChat.map { try ChatIdentifier.resolve($0, db: db) }

        let filters = SearchFilters(
            words: words, sender: senderFilter, isGroup: isGroup, has: has,
            since: since, before: before,
            unansweredHours: unanswered ? clampedUnansweredHours : nil, mentionsMe: mentionsMe
        )
        let scope = ChatScope(named: chatFilter, includeFiltered: includeFiltered)
        let scan = SearchScan(db: db, schema: try db.schema(), filters: filters, sort: sort, pageSize: clampedLimit)
        let deadline = ContinuousClock.now + scanBudget
        let page = try scan.results(
            scope: scope, cursor: resumeAt, budget: ScanBudget(deadline: deadline)
        )
        let countsHidden = scope.hidesChats && cursor == nil
        let hiddenChats = countsHidden ? try scan.hiddenChats(until: deadline) : []
        let filteredHidden = hiddenChats.flatMap { chats in
            scope.filteredHidden(firstPage: cursor == nil) { chats.count }
        }
        let countIncomplete = hiddenChats == nil

        if format == .groupedByChat {
            return try await buildGroupedResponse(
                db: db,
                rows: page.rows,
                query: query,
                words: words,
                nextCursor: page.cursor,
                resolver: resolver,
                filteredHidden: filteredHidden,
                countIncomplete: countIncomplete, stop: page.stop
            )
        } else {
            return try await buildFlatResponse(
                db: db,
                rows: page.rows,
                words: words,
                nextCursor: page.cursor,
                includeContext: includeContext,
                minimal: minimal,
                includeReceipts: includeReceipts,
                resolver: resolver,
                filteredHidden: filteredHidden,
                countIncomplete: countIncomplete, stop: page.stop
            )
        }
    }

}

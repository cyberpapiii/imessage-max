import Foundation
import MCP

enum ListChatsSort: String, CaseIterable {
    case recent = "recent"
    case alphabetical = "alphabetical"
    case mostActive = "most_active"
}

struct ListChatsResponse: Encodable {
    let chats: [ChatInfo]
    let totalChats: Int?
    let totalGroups: Int?
    let totalDms: Int?
    let more: Bool
    let cursor: String?
    var filteredHidden: Int? = nil

    enum CodingKeys: String, CodingKey {
        case chats
        case totalChats = "total_chats"
        case totalGroups = "total_groups"
        case totalDms = "total_dms"
        case more
        case cursor
        case filteredHidden = "filtered_hidden"
    }
}

typealias ChatInfo = ChatListing<ChatInfoDetails>

struct ChatInfoDetails: Encodable {
    let lastMessage: LastMessageSummary?
    let awaitingReply: Bool?
    let recentMessages: [RecentMessage]?

    enum CodingKeys: String, CodingKey {
        case lastMessage = "last_message"
        case awaitingReply = "awaiting_reply"
        case recentMessages = "recent_messages"
    }
}

enum ListChatsTool {
    static let limit = IntArgument(name: "limit", defaultValue: 20, range: 1...100)
    static let recentMessages = IntArgument(name: "recent_messages", defaultValue: 0, range: 0...10)
    /// A full page of endings has to fit in one reply that a client will accept.
    static let maxChatsWithMessages = 50

    static func definition(db: Database, resolver: ContactResolver) -> ToolDefinition {
        let inputSchema: Value = .object([
            "type": "object",
            "properties": .object([
                "limit": .object([
                    "type": "integer",
                    "description": "Maximum chats to return (\(limit.defaultAndMax))",
                ]),
                "since": .object([
                    "type": "string",
                    "description": "Only chats with activity since this time: \(AppleTime.boundFormats). Use it for broad catch-up windows such as \"2d\" or \"yesterday\".",
                ]),
                "recent_messages": .object([
                    "type": "integer",
                    "description": "Also return each chat's last N messages, oldest first, in recent_messages (\(recentMessages.defaultAndMax)). A page then holds at most \(maxChatsWithMessages) chats. They can be older than since. Long texts are shortened.",
                ]),
                "is_group": .object([
                    "type": "boolean",
                    "description": "true for groups only, false for DMs only",
                ]),
                "include_filtered": .object([
                    "type": "boolean",
                    "description": "Include chats Messages.app has filtered as junk or unknown senders (default false)",
                ]),
                "min_participants": .object([
                    "type": "integer",
                    "description": "Filter to chats with at least N participants",
                ]),
                "max_participants": .object([
                    "type": "integer",
                    "description": "Filter to chats with at most N participants",
                ]),
                "sort": .object([
                    "type": "string",
                    "description": "Sort order. \"recent\" sorts by last message, \"most_active\" by message count in the selected window, and \"alphabetical\" by display name.",
                    "enum": ChoiceArgument.schema(ListChatsSort.self),
                ]),
                "cursor": .object([
                    "type": "string",
                    "description": "Pagination cursor from a previous list_chats response",
                ]),
            ]),
            "additionalProperties": false,
        ])

        return ToolDefinition(
            name: "list_chats",
            description: "List recent chats with previews. Returns chat ids for follow-up tool calls and chat names for user-facing summaries. When you explain results to the user, refer to chats by name, not by id. Start here for broad catch-ups and to find chats before you read one in detail. \(AwaitingReply.meaning) To find who is waiting for a reply, call it with since \"7d\", limit \(maxChatsWithMessages) and recent_messages 8, then judge from the text. While more is true, continue with cursor before you say the list is complete. Look for a question or request to the user that later messages skipped, even when the user wrote last. Keep real requests apart from messages where a reply is optional, and say when you are unsure. Totals (total_chats, total_groups, total_dms) appear on the first page only.",
            inputSchema: inputSchema,
            outputSchema: OutputSchema.object,
            annotations: Tool.Annotations(
                title: "List Chats",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let limit = Self.limit.read(arguments)
            let since = try AppleTime.bound(arguments, "since")
            let recentMessages = Self.recentMessages.read(arguments)
            let isGroup = arguments?["is_group"]?.boolValue
            let includeFiltered = arguments?["include_filtered"]?.boolValue ?? false
            let minParticipants = arguments?["min_participants"]?.intValue
            let maxParticipants = arguments?["max_participants"]?.intValue
            let sort: ListChatsSort = try ChoiceArgument.read(arguments, "sort") ?? .recent
            let cursor = try CursorArgument.text(arguments, tool: "list_chats")

            let result = try await execute(
                limit: limit,
                since: since,
                isGroup: isGroup,
                minParticipants: minParticipants,
                maxParticipants: maxParticipants,
                sort: sort,
                cursor: cursor,
                includeFiltered: includeFiltered,
                recentMessages: recentMessages,
                db: db,
                resolver: resolver
            )

            return [.plainText(try FormatUtils.encodeJSON(result))]
        }
    }

    static func execute(
        limit: Int = ListChatsTool.limit.defaultValue,
        since: Int64? = nil,
        isGroup: Bool? = nil,
        minParticipants: Int? = nil,
        maxParticipants: Int? = nil,
        sort: ListChatsSort = .recent,
        cursor: String? = nil,
        includeFiltered: Bool = false,
        recentMessages: Int = ListChatsTool.recentMessages.defaultValue,
        db: Database,
        resolver: ContactResolver
    ) async throws -> ListChatsResponse {
        let messageCount = Self.recentMessages.clamp(recentMessages)
        let clampedLimit = min(Self.limit.clamp(limit), messageCount > 0 ? maxChatsWithMessages : .max)

        let pageStart = try cursor.map { try PageStart($0, sort: sort) }
        let scope = ChatScope(named: nil, includeFiltered: includeFiltered)

        let participants = ParticipantFilter(isGroup: isGroup, min: minParticipants, max: maxParticipants)

        let needsMessageAggregate = since != nil || sort != .alphabetical

        func buildPageQuery(candidateWidth: Int?) -> (String, [Any]) {
            var innerFilter = SQLFragments.notReaction()
            var innerParams: [Any] = []
            if let since {
                innerFilter += "\n                       AND m.date >= ?"
                innerParams.append(since)
            }

            let messageAggregate: String
            if let candidateWidth {
                // The bound is a date, not a row count, so every message that
                // shares the oldest date is in. A chat left out by a tie would
                // sort before the cursor and be missing from the next page too.
                messageAggregate = """
                    (SELECT cmj.chat_id AS chat_id, 0 AS n, MAX(m.date) AS last_date
                     FROM message m
                     CROSS JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                     WHERE \(innerFilter)
                       AND m.date >= COALESCE(
                         (SELECT date FROM message ORDER BY date DESC LIMIT 1 OFFSET \(candidateWidth - 1)), \(Int64.min))
                     GROUP BY cmj.chat_id) msg ON msg.chat_id = c.ROWID
                    """
            } else {
                messageAggregate = """
                    (SELECT cmj.chat_id AS chat_id,
                            COUNT(*) AS n,
                            MAX(m.date) AS last_date
                     FROM chat_message_join cmj
                     JOIN message m ON m.ROWID = cmj.message_id
                     WHERE \(innerFilter)
                     GROUP BY cmj.chat_id) msg ON msg.chat_id = c.ROWID
                    """
            }

            let qb = QueryBuilder()
            qb.select(
                "c.ROWID as id",
                "c.guid",
                "c.display_name",
                needsMessageAggregate ? "COALESCE(msg.n, 0) as message_count" : "0 as message_count",
                // msg's columns have names distinct from these aliases, because
                // HAVING would otherwise bind the uncoalesced column.
                needsMessageAggregate ? "COALESCE(msg.last_date, 0) as last_message_date" : "NULL as last_message_date"
            )
            .from("chat c")

            if let shown = scope.shownPredicate() {
                qb.where(shown)
            }
            participants.apply(to: qb)

            if since != nil || candidateWidth != nil {
                qb.join(messageAggregate, params: innerParams)
            } else if needsMessageAggregate {
                qb.leftJoin(messageAggregate)
            }

            qb.groupBy("c.ROWID")

            pageStart?.apply(to: qb)

            switch sort {
            case .recent:
                qb.orderBy("last_message_date DESC", "c.ROWID DESC")
            case .mostActive:
                qb.orderBy("message_count DESC", "last_message_date DESC", "c.ROWID DESC")
            case .alphabetical:
                qb.orderBy("COALESCE(c.display_name, '') ASC", "c.ROWID ASC")
            }

            qb.limit(clampedLimit + 1)

            return qb.build()
        }

        let candidateWidths: [Int?] = sort == .recent && pageStart == nil
            ? [2_000, 20_000, 200_000, nil]
            : [nil]

        var fetchedRows: [ChatRow] = []
        for candidateWidth in candidateWidths {
            let (sql, params) = buildPageQuery(candidateWidth: candidateWidth)
            fetchedRows = try db.query(sql, params: params) { row in
                ChatRow(
                    id: row.int(0),
                    guid: row.string(1),
                    displayName: row.string(2),
                    messageCount: row.int(3),
                    lastMessageDate: row.optionalInt(4)
                )
            }
            if candidateWidth == nil || fetchedRows.count > clampedLimit {
                break
            }
        }

        let hasMore = fetchedRows.count > clampedLimit
        let chatRows = Array(fetchedRows.prefix(clampedLimit))

        let page = try await ChatPage.build(
            chatRows.map { ChatPage.Chat(id: $0.id, guid: $0.guid, explicitName: $0.displayName, newestDate: $0.lastMessageDate) },
            lastMessages: ChatPage.LastMessageOptions(),
            db: db,
            resolver: resolver
        )
        let endings = try await RecentMessages.byChat(chatRows.map(\.id), count: messageCount, db: db, resolver: resolver)
        let chats = chatRows.compactMap { row in
            page[row.id].map { entry in
                ChatInfo(
                    chat: entry.summary,
                    details: ChatInfoDetails(
                        lastMessage: entry.lastMessage?.info,
                        awaitingReply: entry.lastMessage?.awaitingReply,
                        recentMessages: messageCount > 0 ? endings[row.id] ?? [] : nil
                    )
                )
            }
        }

        let totals = cursor == nil ? try getTotals(db: db, scope: scope) : nil
        let filteredHidden = try scope.filteredHidden(firstPage: cursor == nil) {
            try getFilteredHidden(db: db, participants: participants, since: since)
        }

        let nextCursor: String?
        if hasMore, let last = chatRows.last {
            switch sort {
            case .recent:
                nextCursor = ChatListCursor.encode(
                    primary: last.lastMessageDate,
                    secondary: nil,
                    chatId: last.id
                )
            case .mostActive:
                nextCursor = ChatListCursor.encode(
                    primary: last.messageCount,
                    secondary: last.lastMessageDate,
                    chatId: last.id
                )
            case .alphabetical:
                nextCursor = ChatListCursor.encodeName(
                    name: last.displayName ?? "",
                    chatId: last.id
                )
            }
        } else {
            nextCursor = nil
        }

        return ListChatsResponse(
            chats: chats,
            totalChats: totals?.total,
            totalGroups: totals?.groups,
            totalDms: totals?.dms,
            more: nextCursor != nil,
            cursor: nextCursor,
            filteredHidden: filteredHidden
        )
    }

    private struct ParticipantFilter {
        let isGroup: Bool?
        let min: Int?
        let max: Int?

        func apply(to query: QueryBuilder) {
            if let min { query.where("\(SQLFragments.participantCount()) >= ?", min) }
            if let max { query.where("\(SQLFragments.participantCount()) <= ?", max) }
            if let isGroup { query.where(isGroup ? SQLFragments.isGroup() : SQLFragments.isDirect()) }
        }
    }

    private enum PageStart {
        case recent(date: Int64, chatId: Int64)
        case mostActive(count: Int64, date: Int64, chatId: Int64)
        case alphabetical(name: String, chatId: Int64)

        /// Throws for a cursor from another sort, whose numbers mean something else.
        init(_ cursor: String, sort: ListChatsSort) throws {
            let numbers = ChatListCursor.decode(cursor)
            switch sort {
            case .recent:
                if let numbers, numbers.secondary == nil {
                    self = .recent(date: numbers.primary, chatId: numbers.chatId)
                    return
                }
            case .mostActive:
                if let numbers, let date = numbers.secondary {
                    self = .mostActive(count: numbers.primary, date: date, chatId: numbers.chatId)
                    return
                }
            case .alphabetical:
                if let last = ChatListCursor.decodeName(cursor) {
                    self = .alphabetical(name: last.name, chatId: last.chatId)
                    return
                }
            }
            throw ToolFailure.invalidCursor(tool: "list_chats with sort \(sort.rawValue)")
        }

        func apply(to query: QueryBuilder) {
            switch self {
            case let .recent(date, chatId):
                query.having(
                    "(last_message_date < ? OR (last_message_date = ? AND c.ROWID < ?))",
                    date, date, chatId
                )
            case let .mostActive(count, date, chatId):
                query.having(
                    """
                    (message_count < ?
                     OR (message_count = ? AND last_message_date < ?)
                     OR (message_count = ? AND last_message_date = ? AND c.ROWID < ?))
                    """,
                    count, count, date, count, date, chatId
                )
            case let .alphabetical(name, chatId):
                query.having(
                    """
                    (COALESCE(c.display_name, '') > ?
                     OR (COALESCE(c.display_name, '') = ? AND c.ROWID > ?))
                    """,
                    name, name, chatId
                )
            }
        }
    }

    private struct ChatRow {
        let id: Int64
        let guid: String?
        let displayName: String?
        let messageCount: Int64
        let lastMessageDate: Int64?
    }

    private static func getTotals(db: Database, scope: ChatScope) throws -> (total: Int, groups: Int, dms: Int) {
        let filter = scope.shownPredicate().map { "WHERE \($0)" } ?? ""
        let sql = """
            SELECT
                COUNT(*) as total,
                SUM(CASE WHEN \(SQLFragments.isGroup(count: "cnt")) THEN 1 ELSE 0 END) as groups,
                SUM(CASE WHEN \(SQLFragments.isDirect(count: "cnt")) THEN 1 ELSE 0 END) as dms
            FROM (
                SELECT \(SQLFragments.participantCount()) as cnt
                FROM chat c
                \(filter)
            )
            """

        let rows = try db.query(sql, params: []) { row in
            (
                total: Int(row.int(0)),
                groups: Int(row.int(1)),
                dms: Int(row.int(2))
            )
        }

        return rows.first ?? (0, 0, 0)
    }

    private static func getFilteredHidden(
        db: Database, participants: ParticipantFilter, since: Int64?
    ) throws -> Int {
        let query = QueryBuilder()
            .select("COUNT(*)")
            .from("chat c")
            .where(SQLFragments.hiddenChat())
        participants.apply(to: query)
        if let since {
            query.where(
                """
                EXISTS (
                  SELECT 1
                  FROM chat_message_join cmj
                  JOIN message m ON m.ROWID = cmj.message_id
                  WHERE cmj.chat_id = c.ROWID
                    AND \(SQLFragments.notReaction())
                    AND m.date >= ?
                )
                """,
                since
            )
        }
        let (sql, params) = query.build()
        return try db.query(sql, params: params) { Int($0.int(0)) }.first ?? 0
    }
}

import Foundation
import MCP

enum FindChatTool {
    static let limit = IntArgument(name: "limit", defaultValue: 5, range: 1...50)

    static let name = "find_chat"
    static let description = "Find one chat by participants, name, or recent message text when you already know which conversation you want. To find a person, including one you have never messaged, use find_contact. Use the returned chat ids in follow-up tool calls. When you explain results to the user, refer to chats by name, not by id."


    static let inputSchema: Value = .object([
        "type": "object",
        "properties": .object([
            "participants": .object([
                "type": "array",
                "items": .object(["type": "string"]),
                "description": "Participant names or phone numbers to match",
            ]),
            "name": .object([
                "type": "string",
                "description": "Chat display name to search for (fuzzy match)",
            ]),
            "contains_recent": .object([
                "type": "string",
                "description": "Phrase in a message body, saved link title or summary, or saved voice transcript (case-insensitive). The lookup reads newest first for up to \(ScanBudget.perCall.components.seconds) seconds. When it runs out of time, partial is true and searched_to marks how far it got.",
            ]),
            "is_group": .object([
                "type": "boolean",
                "description": "Filter to group chats only (true) or DMs only (false)",
            ]),
            "include_filtered": .object([
                "type": "boolean",
                "description": "Include chats Messages.app has filtered as junk or unknown senders (default false)",
            ]),
            "limit": .object([
                "type": "integer",
                "description": "Maximum results to return (\(limit.defaultAndMax)). Raise it when more is true.",
                "default": .int(limit.defaultValue),
            ]),
        ]),
        "additionalProperties": false,
    ])


    struct Parameters {
        let participants: [String]?
        let name: String?
        let containsRecent: String?
        let isGroup: Bool?
        let includeFiltered: Bool
        let limit: Int

        init(from arguments: [String: Value]?) {
            self.participants = arguments?["participants"]?.arrayValue?.compactMap { $0.stringValue }
            self.name = arguments?["name"]?.stringValue
            self.containsRecent = arguments?["contains_recent"]?.stringValue
            self.isGroup = arguments?["is_group"]?.boolValue
            self.includeFiltered = arguments?["include_filtered"]?.boolValue ?? false
            self.limit = FindChatTool.limit.read(arguments)
        }
    }


    typealias ChatResult = ChatListing<ChatResultDetails>

    struct ChatResultDetails: Encodable {
        let lastMessage: LastMessageSummary?
        let participants: [ChatParticipant]
        let match: MatchInfo
        let identity: ChatIdentity

        enum CodingKeys: String, CodingKey {
            case lastMessage = "last_message"
            case participants, match, identity
        }
    }

    struct Response: Encodable {
        let chats: [ChatResult]
        let more: Bool
        let filteredHidden: Int?
        let countIncomplete: Bool?
        let partial: Bool?
        let searchedTo: String?

        enum CodingKeys: String, CodingKey {
            case chats, more, partial
            case filteredHidden = "filtered_hidden"
            case countIncomplete = "filtered_hidden_incomplete"
            case searchedTo = "searched_to"
        }
    }


    static func definition(db database: Database, resolver: ContactResolver) -> ToolDefinition {
        return ToolDefinition(
            name: name,
            description: description,
            inputSchema: inputSchema,
            outputSchema: OutputSchema.object,
            annotations: Tool.Annotations(
                title: "Find Chat",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await execute(arguments: arguments, database: database, resolver: resolver)
        }
    }


    static func execute(
        arguments: [String: Value]?,
        database: Database,
        resolver: ContactResolver,
        scanBudget: Duration = ScanBudget.perCall
    ) async throws -> [Tool.Content] {
        let params = Parameters(from: arguments)

        guard params.participants != nil || params.name != nil || params.containsRecent != nil else {
            throw ToolFailure("validation_error", "At least one of participants, name, or contains_recent is required")
        }

        var results: [ChatResult] = []
        var more = false
        var stop: SearchScanStop?
        var hiddenMatches: Set<Int64>? = []
        let scope = ChatScope(named: nil, includeFiltered: params.includeFiltered)
        let shown = scope.shownPredicate() ?? "1"

        if let participants = params.participants, !participants.isEmpty {
            let match = await ParticipantChats.resolve(participants, resolver: resolver)
            let chats = try match.chats(
                db: database,
                chatPredicate: scope.shownPredicate(),
                isGroup: params.isGroup,
                order: .exactSizeFirst,
                limit: params.limit + 1
            )
            more = chats.count > params.limit
            results.append(contentsOf: try await buildChatResults(
                database: database,
                chats: chats.prefix(params.limit).map { ResolvedChat(id: $0.id, guid: $0.guid, displayName: $0.displayName) },
                resolver: resolver,
                matchType: "participants"
            ))
            if scope.hidesChats {
                hiddenMatches?.formUnion(try match.chats(
                    db: database,
                    chatPredicate: SQLFragments.hiddenChat(),
                    isGroup: params.isGroup,
                    order: .recent,
                    limit: -1
                ).map(\.id))
            }
        }

        if let name = params.name, results.isEmpty {
            let chats = try await findChatsByName(
                database: database,
                name: name,
                limit: params.limit + 1,
                isGroup: params.isGroup,
                chatPredicate: shown,
                resolver: resolver
            )
            more = chats.count > params.limit
            results.append(contentsOf: try await buildChatResults(
                database: database,
                chats: Array(chats.prefix(params.limit)),
                resolver: resolver,
                matchType: "name"
            ))
            if scope.hidesChats {
                hiddenMatches?.formUnion(try await findChatsByName(
                    database: database,
                    name: name,
                    limit: nil,
                    isGroup: params.isGroup,
                    chatPredicate: SQLFragments.hiddenChat(),
                    resolver: resolver
                ).map(\.id))
            }
        }

        if let containsRecent = params.containsRecent, results.isEmpty {
            let scan = SearchScan(
                db: database, schema: try database.schema(),
                filters: SearchFilters(words: SearchWords(phrase: containsRecent), isGroup: params.isGroup),
                sort: .recentFirst, pageSize: params.limit + 1, onePerChat: true
            )
            let deadline = ContinuousClock.now + scanBudget
            let page = try scan.results(scope: scope, cursor: nil, budget: ScanBudget(deadline: deadline))
            more = page.rows.count > params.limit || page.stop != nil
            stop = page.stop
            var matches: [Int64: MatchInfo] = [:]
            for row in page.rows.prefix(params.limit) {
                if let evidence = scan.filters.words?.evidence(for: row.message) {
                    matches[row.chatId] = MatchInfo(
                        type: "content", matchedIn: evidence.sources,
                        linkURL: SummaryPreviewFormatter.previewURL(in: row.message.text, matchedIn: evidence.sources),
                        excerpt: evidence.excerpt,
                        messageId: MessageIdentifier.format(row.message.id), linkTitle: row.message.preview?.shortTitle)
                }
            }
            results.append(contentsOf: try await buildChatResults(
                database: database,
                chats: try ChatLookup.chats(page.rows.prefix(params.limit).map(\.chatId), db: database),
                resolver: resolver,
                matchType: "content", matches: matches
            ))
            if scope.hidesChats {
                hiddenMatches = try scan.hiddenChats(until: deadline)?.union(hiddenMatches ?? [])
            }
        }

        let response = Response(
            chats: results,
            more: more,
            filteredHidden: hiddenMatches.flatMap { hidden in scope.filteredHidden { hidden.count } },
            countIncomplete: hiddenMatches == nil ? true : nil,
            partial: stop.map { _ in true },
            searchedTo: stop?.searchedTo
        )

        return [.plainText(try FormatUtils.encodeJSON(response))]
    }


    private static func groupFilterSQL(isGroup: Bool?) -> String {
        guard let isGroup else { return "" }
        return " AND " + (isGroup ? SQLFragments.isGroup() : SQLFragments.isDirect())
    }

    private static func findChatsByName(
        database: Database,
        name: String,
        limit: Int?,
        isGroup: Bool?,
        chatPredicate: String,
        resolver: ContactResolver
    ) async throws -> [ResolvedChat] {
        var chats = try findChatsByDisplayName(
            database: database,
            name: name,
            limit: limit,
            isGroup: isGroup,
            chatPredicate: chatPredicate
        )
        if chats.count < limit ?? .max, isGroup != true {
            let unnamed = try await findUnnamedDMsByParticipantName(
                database: database,
                name: name,
                limit: limit.map { $0 - chats.count },
                chatPredicate: chatPredicate,
                resolver: resolver
            )
            var seen = Set(chats.map(\.id))
            for chat in unnamed where seen.insert(chat.id).inserted {
                chats.append(chat)
            }
        }
        return chats
    }

    private static func findChatsByDisplayName(
        database: Database,
        name: String,
        limit: Int?,
        isGroup: Bool?,
        chatPredicate: String
    ) throws -> [ResolvedChat] {
        let escaped = QueryBuilder.escapeLike(name)
        let groupSQL = groupFilterSQL(isGroup: isGroup)
        let sql = """
            SELECT c.ROWID as id, c.guid, c.display_name
            FROM chat c
            WHERE c.display_name LIKE ? ESCAPE '\\'
            \(groupSQL)
            AND \(chatPredicate)
            ORDER BY \(SQLFragments.newestChatFirst())
            LIMIT ?
            """

        // SQLite reads a negative LIMIT as no limit.
        return try database.query(sql, params: ["%\(escaped)%", limit ?? -1]) { row in
            ResolvedChat(
                id: row.int(0),
                guid: row.string(1),
                displayName: row.string(2)
            )
        }
    }

    private static func findUnnamedDMsByParticipantName(
        database: Database,
        name: String,
        limit: Int?,
        chatPredicate: String,
        resolver: ContactResolver
    ) async throws -> [ResolvedChat] {
        let matches = await resolver.searchByName(name)
        guard !matches.isEmpty, limit ?? 1 > 0 else { return [] }

        let handles = Array(Set(matches.map(\.handle)))
        let sql = """
            SELECT c.ROWID as id, c.guid, c.display_name
            FROM chat c
            JOIN chat_handle_join chj ON chj.chat_id = c.ROWID
            JOIN handle h ON h.ROWID = chj.handle_id
            WHERE (c.display_name IS NULL OR TRIM(c.display_name) = '')
              AND \(HandleLookup.matches(handles))
              AND \(SQLFragments.isDirect())
              AND \(chatPredicate)
            GROUP BY c.ROWID
            ORDER BY \(SQLFragments.newestChatFirst())
            LIMIT ?
            """
        var params: [Any] = handles.map { $0 as Any }
        params.append(limit ?? -1)

        return try database.query(sql, params: params) { row in
            ResolvedChat(
                id: row.int(0),
                guid: row.string(1),
                displayName: row.string(2)
            )
        }
    }

    private static func buildChatResults(
        database: Database,
        chats: [ResolvedChat],
        resolver: ContactResolver,
        matchType: String, matches: [Int64: MatchInfo] = [:]
    ) async throws -> [ChatResult] {
        let page = try await ChatPage.build(
            chats.map { ChatPage.Chat(id: $0.id, guid: $0.guid, explicitName: $0.displayName) },
            lastMessages: ChatPage.LastMessageOptions(agoFallback: nil),
            db: database,
            resolver: resolver
        )
        let results = chats.compactMap { chat in
            page[chat.id].map { entry in
                ChatResult(
                    chat: entry.summary,
                    details: ChatResultDetails(
                        lastMessage: entry.lastMessage?.info,
                        participants: IdentityDisplayFormatter.participants(entry.identity.participants),
                        match: matches[chat.id] ?? MatchInfo(type: matchType),
                        identity: entry.identity
                    )
                )
            }
        }
        return results
    }
}

import Foundation

struct ParticipantChats {
    struct Chat {
        let id: Int64
        let guid: String?
        let displayName: String?
        let participantCount: Int
    }

    enum Order {
        case recent
        case exactSizeFirst
    }

    let handleGroups: [[String]]
    let unresolved: [String]

    static func resolve(_ participants: [String], resolver: ContactResolver) async -> ParticipantChats {
        var groups: [[String]] = []
        var unresolved: [String] = []
        for participant in participants {
            let handles = await SenderFilter.exactHandles(for: participant, resolver: resolver)
            if handles.isEmpty {
                unresolved.append(participant)
            } else {
                groups.append(handles)
            }
        }
        return ParticipantChats(handleGroups: groups, unresolved: unresolved)
    }

    private var matchesNothing: Bool { handleGroups.isEmpty || !unresolved.isEmpty }

    func chats(
        db: Database,
        chatPredicate: String? = nil,
        isGroup: Bool? = nil,
        noOneElse: Bool = false,
        order: Order,
        limit: Int
    ) throws -> [Chat] {
        guard !matchesNothing else { return [] }
        let (filter, params) = whereClause(chatPredicate: chatPredicate, isGroup: isGroup, noOneElse: noOneElse)
        let ordering: String
        var orderParams: [Any] = []
        switch order {
        case .recent:
            ordering = SQLFragments.newestChatFirst()
        case .exactSizeFirst:
            ordering = "(participant_count = ?) DESC, \(SQLFragments.newestChatFirst())"
            orderParams.append(handleGroups.count)
        }
        let sql = """
            SELECT c.ROWID, c.guid, c.display_name, \(SQLFragments.participantCount()) AS participant_count
            FROM chat c
            WHERE \(filter)
            ORDER BY \(ordering)
            LIMIT ?
            """
        return try db.query(sql, params: params + orderParams + [limit]) { row in
            Chat(id: row.int(0), guid: row.string(1), displayName: row.string(2), participantCount: Int(row.int(3)))
        }
    }

    private func whereClause(chatPredicate: String?, isGroup: Bool?, noOneElse: Bool) -> (String, [Any]) {
        var clauses: [String] = []
        var params: [Any] = []
        for group in handleGroups {
            clauses.append("""
                c.ROWID IN (SELECT chj.chat_id FROM chat_handle_join chj
                            JOIN handle h ON h.ROWID = chj.handle_id
                            WHERE \(HandleLookup.matches(group)))
                """)
            params += group.map { $0 as Any }
        }
        if noOneElse {
            let everyone = handleGroups.flatMap { $0 }
            clauses.append("""
                NOT EXISTS (SELECT 1 FROM chat_handle_join other
                            JOIN handle oh ON oh.ROWID = other.handle_id
                            WHERE other.chat_id = c.ROWID AND NOT (\(HandleLookup.matches(everyone, alias: "oh"))))
                """)
            params += everyone.map { $0 as Any }
        }
        if let isGroup {
            clauses.append(isGroup ? SQLFragments.isGroup() : SQLFragments.isDirect())
        }
        if let chatPredicate {
            clauses.append(chatPredicate)
        }
        return (clauses.joined(separator: "\n  AND "), params)
    }
}

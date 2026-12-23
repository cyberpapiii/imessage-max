import Foundation

enum ChatLookup {
    struct NotFound: Error {
        let chatId: String
    }

    private static let select = "SELECT c.ROWID, c.guid, c.display_name FROM chat c"
    private static func map(_ row: SQLiteRow) -> ResolvedChat {
        ResolvedChat(id: row.int(0), guid: row.string(1), displayName: row.string(2))
    }

    /// The chats with these ids, in the order given.
    static func chats(_ ids: [Int64], db: Database) throws -> [ResolvedChat] {
        guard !ids.isEmpty else { return [] }
        let found = try db.query(
            "\(select) WHERE c.ROWID IN (\(SQLFragments.placeholders(ids.count)))", params: ids, map: map)
        let byId = Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0) })
        return ids.compactMap { byId[$0] }
    }

    static func find(_ raw: String, db: Database) throws -> ResolvedChat {
        let rows: [ResolvedChat]
        if let id = ChatIdentifier.parseRowId(raw) {
            rows = try db.query("\(select) WHERE c.ROWID = ?", params: [id], map: map)
        } else {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { throw NotFound(chatId: raw) }
            rows = try db.query(
                """
                \(select) WHERE c.guid LIKE ? ESCAPE '\\'
                ORDER BY \(SQLFragments.newestChatFirst())
                LIMIT 1
                """,
                params: ["%\(QueryBuilder.escapeLike(trimmed))%"],
                map: map
            )
        }
        guard let chat = rows.first else { throw NotFound(chatId: raw) }
        return chat
    }
}

struct ResolvedChat {
    let id: Int64
    let guid: String?
    let displayName: String?
}

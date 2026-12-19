import Foundation

enum HandleLookup {
    /// A 1:1 chat: `chat.style` 45 (a group is 43) with one participant.
    static func isDirectChat(_ alias: String = "c") -> String {
        "(\(alias).style = 45 AND \(SQLFragments.participantCount(alias)) = 1)"
    }

    /// The handle's 1:1 chat with the newest message. A group that everyone
    /// else left has one participant too, but it is not the DM. Duplicate
    /// DMs, one per service or left over from an old thread, are common, and
    /// the newest one is where the conversation is.
    static func latestDirectChat(for handle: String, db: Database) throws -> (chatId: Int64, guid: String)? {
        let rows: [(chatId: Int64, guid: String)] = try db.query(
            """
            SELECT c.ROWID, c.guid
            FROM chat c
            WHERE \(Self.isDirectChat())
              AND COALESCE(c.guid, '') != ''
              AND EXISTS (
                  SELECT 1 FROM chat_handle_join chj
                  JOIN handle h ON chj.handle_id = h.ROWID
                  WHERE chj.chat_id = c.ROWID AND h.id = ?
              )
            ORDER BY \(SQLFragments.newestChatFirst())
            LIMIT 1
            """,
            params: [handle]
        ) { row in
            (chatId: row.int(0), guid: row.string(1) ?? "")
        }
        return rows.first
    }

    /// The chat.db handle id for a Contacts number or email, or nil when
    /// Messages has never seen it.
    static func messagesHandle(for contactHandle: String, db: Database) throws -> String? {
        let sql = contactHandle.contains("@")
            ? "SELECT id FROM handle WHERE LOWER(id) = LOWER(?) LIMIT 1"
            : "SELECT id FROM handle WHERE id = ? LIMIT 1"
        let ids: [String?] = try db.query(sql, params: [contactHandle]) { row in row.string(0) }
        return ids.first ?? nil
    }

    /// chat.db's handle row for each Contacts number or email that Messages
    /// has seen, keyed by the Contacts form (E.164, or a lowercased email),
    /// with the date of the newest message from or to it.
    static func messagesHandles(
        for handles: [String],
        db: Database
    ) throws -> [String: (id: String, lastDate: Int64?)] {
        let emails = handles.filter { $0.contains("@") }
        let numbers = handles.filter { !$0.contains("@") }
        var clauses: [String] = []
        if !numbers.isEmpty { clauses.append("h.id IN (\(SQLFragments.placeholders(numbers.count)))") }
        if !emails.isEmpty { clauses.append("LOWER(h.id) IN (\(SQLFragments.placeholders(emails.count)))") }
        guard !clauses.isEmpty else { return [:] }

        let rows: [(id: String, lastDate: Int64?)] = try db.query(
            """
            SELECT h.id, MAX(m.date)
            FROM handle h
            LEFT JOIN message m ON m.handle_id = h.ROWID
            WHERE \(clauses.joined(separator: " OR "))
            GROUP BY h.id
            """,
            params: numbers + emails
        ) { row in
            (id: row.string(0) ?? "", lastDate: row.optionalInt(1))
        }

        var known: [String: (id: String, lastDate: Int64?)] = [:]
        for row in rows {
            let key = row.id.contains("@") ? row.id.lowercased() : row.id
            if let existing = known[key], (existing.lastDate ?? .min) >= (row.lastDate ?? .min) { continue }
            known[key] = row
        }
        return known
    }
}

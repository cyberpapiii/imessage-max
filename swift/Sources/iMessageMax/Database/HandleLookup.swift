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
                  WHERE chj.chat_id = c.ROWID AND \(matches([handle]))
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

    /// Whether `alias.id` is one of `handles`, which bind in order. Messages
    /// can store an email in any case.
    static func matches(_ handles: [String], alias: String = "h") -> String {
        let collation = handles.contains { $0.contains("@") } ? " COLLATE NOCASE" : ""
        return "\(alias).id\(collation) IN (\(SQLFragments.placeholders(handles.count)))"
    }

    /// The chat.db handle id for a Contacts number or email, or nil when
    /// Messages has never seen it.
    static func messagesHandle(for contactHandle: String, db: Database) throws -> String? {
        try messagesHandles(for: [contactHandle], db: db)[key(contactHandle)]?.id
    }

    /// chat.db's handle row for each Contacts number or email that Messages
    /// has seen, keyed by the Contacts form (E.164, or a lowercased email),
    /// with the date of the newest message from or to it. Of an email in two
    /// spellings, the one with the newest message.
    static func messagesHandles(
        for handles: [String],
        db: Database
    ) throws -> [String: (id: String, lastDate: Int64?)] {
        guard !handles.isEmpty else { return [:] }
        let rows: [(id: String, lastDate: Int64?)] = try db.query(
            """
            SELECT h.id, MAX(m.date)
            FROM handle h
            LEFT JOIN message m ON m.handle_id = h.ROWID
            WHERE \(matches(handles))
            GROUP BY h.id
            """,
            params: handles
        ) { row in
            (id: row.string(0) ?? "", lastDate: row.optionalInt(1))
        }

        var known: [String: (id: String, lastDate: Int64?)] = [:]
        for row in rows {
            if let existing = known[key(row.id)], (existing.lastDate ?? .min) >= (row.lastDate ?? .min) { continue }
            known[key(row.id)] = row
        }
        return known
    }

    private static func key(_ handle: String) -> String {
        handle.contains("@") ? handle.lowercased() : handle
    }
}

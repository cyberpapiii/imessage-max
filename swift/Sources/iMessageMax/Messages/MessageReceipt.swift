import Foundation

/// Report positive evidence only for outgoing direct iMessages.
/// In particular, date_read on incoming rows records our own activity.
struct MessageReceipt {
    let delivered: Bool?
    let deliveredAt: String?
    let readAt: String?

    static func load(ids: Set<Int64>, db: Database) throws -> [Int64: MessageReceipt] {
        guard !ids.isEmpty else { return [:] }
        let schema = try db.schema()
        guard schema.has(.messageService), schema.has(.messageItemType),
              schema.has(.messageDateDelivered) || schema.has(.messageDateRead) || schema.has(.messageIsDelivered) else { return [:] }
        let delivered = schema.has(.messageDateDelivered) ? "m.date_delivered" : "NULL"
        let read = schema.has(.messageDateRead) ? "m.date_read" : "NULL"
        let flag = schema.has(.messageIsDelivered) ? "m.is_delivered" : "0"
        let sql = """
            SELECT m.ROWID, \(delivered), \(read), \(flag), m.date
            FROM message m
            WHERE m.ROWID IN (\(SQLFragments.placeholders(ids.count)))
              AND m.is_from_me = 1 AND m.service = 'iMessage' AND m.error = 0
              AND \(SQLFragments.conversational())
              AND (
                SELECT MIN(\(HandleLookup.isDirectChat())) FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id
                WHERE j.message_id = m.ROWID
              )
            """
        let pairs = try db.query(sql, params: Array(ids)) { row in
            func timestamp(_ value: Int64) -> String? {
                guard value > 0, value >= row.int(4) else { return nil }
                return TimeUtils.formatISO(AppleTime.toDate(value))
            }
            let at = timestamp(row.int(1))
            return (row.int(0), MessageReceipt(delivered: row.int(3) == 1 || at != nil ? true : nil,
                                               deliveredAt: at, readAt: timestamp(row.int(2))))
        }
        return Dictionary(uniqueKeysWithValues: pairs)
    }
}

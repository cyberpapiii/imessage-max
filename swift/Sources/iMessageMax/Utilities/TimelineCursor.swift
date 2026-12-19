import Foundation

enum TimelineOrder: String {
    case recentFirst = "recent_first"
    case oldestFirst = "oldest_first"
}

extension QueryBuilder {
    @discardableResult
    func timeline(_ order: TimelineOrder, after cursor: TimelineCursor?) -> QueryBuilder {
        let descending = order == .recentFirst
        if let bound = cursor?.predicate(descending: descending) {
            self.where(bound.sql, params: bound.params)
        }
        let direction = descending ? "DESC" : "ASC"
        return orderBy("m.date \(direction)", "m.ROWID \(direction)")
    }

    @discardableResult
    func dates(since: Int64?, before: Int64?) -> QueryBuilder {
        if let since { self.where("m.date >= ?", since) }
        if let before { self.where("m.date <= ?", before) }
        return self
    }
}

struct TimelineCursor: Equatable {
    let date: Int64
    let messageId: Int64

    static func encode(date: Int64?, messageId: Int64) -> String? {
        guard let date else { return nil }
        return "\(date):\(messageId)"
    }

    static func next(after last: MessageRecord?, pageFull: Bool) -> String? {
        guard pageFull, let last else { return nil }
        return encode(date: last.date, messageId: last.id)
    }

    static func next(
        kept: [MessageRecord],
        limit: Int,
        fetched: [MessageRecord],
        fetchLimit: Int
    ) -> String? {
        if kept.count >= limit {
            return next(after: kept.prefix(limit).last, pageFull: true)
        }
        return next(after: fetched.last, pageFull: fetched.count >= fetchLimit)
    }

    static func decode(_ raw: String) -> TimelineCursor? {
        let parts = raw.split(separator: ":")
        guard parts.count == 2,
              let date = Int64(parts[0]),
              let messageId = Int64(parts[1]) else {
            return nil
        }
        return TimelineCursor(date: date, messageId: messageId)
    }

    /// Rows past this cursor in date, then ROWID, order. The leading
    /// `date <= ?` (or `>=`) is a plain range, so SQLite walks the date index
    /// from the cursor and stops at the LIMIT. The equivalent `date < ? OR
    /// (date = ? AND ROWID < ?)` led it to collect and sort every older row:
    /// 0.89 s against 2 ms per page over 500k messages.
    func predicate(descending: Bool, _ alias: String = "m") -> (sql: String, params: [Any]) {
        let op = descending ? "<" : ">"
        return (
            "(\(alias).date \(op)= ? AND (\(alias).date \(op) ? OR \(alias).ROWID \(op) ?))",
            [date, date, messageId]
        )
    }
}

struct ChatListCursor: Equatable {
    let primary: Int64
    let secondary: Int64?
    let chatId: Int64

    static func encode(primary: Int64?, secondary: Int64?, chatId: Int64) -> String? {
        guard let primary else { return nil }
        if let secondary {
            return "\(primary):\(secondary):\(chatId)"
        }
        return "\(primary):\(chatId)"
    }

    static func decode(_ raw: String) -> ChatListCursor? {
        if raw.hasPrefix("n:") { return nil }
        let parts = raw.split(separator: ":")
        if parts.count == 2,
           let primary = Int64(parts[0]),
           let chatId = Int64(parts[1]) {
            return ChatListCursor(primary: primary, secondary: nil, chatId: chatId)
        }
        if parts.count == 3,
           let primary = Int64(parts[0]),
           let secondary = Int64(parts[1]),
           let chatId = Int64(parts[2]) {
            return ChatListCursor(primary: primary, secondary: secondary, chatId: chatId)
        }
        return nil
    }

    static func encodeName(name: String, chatId: Int64) -> String {
        "n:\(name):\(chatId)"
    }

    static func decodeName(_ raw: String) -> (name: String, chatId: Int64)? {
        guard raw.hasPrefix("n:") else { return nil }
        let body = String(raw.dropFirst(2))
        guard let colon = body.lastIndex(of: ":") else { return nil }
        let name = String(body[..<colon])
        let idPart = String(body[body.index(after: colon)...])
        guard let chatId = Int64(idPart) else { return nil }
        return (name, chatId)
    }
}

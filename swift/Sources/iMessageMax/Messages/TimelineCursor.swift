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

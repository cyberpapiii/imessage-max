import Foundation

enum TimelineOrder: String, CaseIterable {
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
    /// nil after a message that has no date.
    let date: Int64?
    let messageId: Int64

    private static let undated = "-"

    static func encode(date: Int64?, messageId: Int64) -> String {
        "\(date.map(String.init) ?? undated):\(messageId)"
    }

    static func next(after last: MessageRecord?, pageFull: Bool) -> String? {
        guard pageFull, let last else { return nil }
        return encode(date: last.date, messageId: last.id)
    }

    static func decode(_ raw: String) -> TimelineCursor? {
        let parts = raw.split(separator: ":")
        guard parts.count == 2, let messageId = Int64(parts[1]) else { return nil }
        if parts[0] == undated { return TimelineCursor(date: nil, messageId: messageId) }
        guard let date = Int64(parts[0]) else { return nil }
        return TimelineCursor(date: date, messageId: messageId)
    }

    /// Rows up to and including this cursor, as one range on the date index.
    /// An undated cursor stands for all undated rows, which sort first oldest first.
    func reachedPredicate(descending: Bool, _ alias: String = "m") -> (sql: String, params: [Any]) {
        guard let date else { return ("\(alias).date IS NULL", []) }
        let op = descending ? ">" : "<"
        return (
            "(\(alias).date \(op)= ? AND (\(alias).date \(op) ? OR \(alias).ROWID \(op)= ?))",
            [date, date, messageId]
        )
    }

    /// Where to read on once a page after this cursor has run out of dated
    /// messages, or nil when that page left nothing out.
    func undatedRest(_ order: TimelineOrder) -> TimelineCursor? {
        order == .recentFirst && date != nil ? TimelineCursor(date: nil, messageId: .max) : nil
    }

    /// Rows past this cursor in date, then ROWID, order. The leading
    /// `date <= ?` (or `>=`) is a plain range, so SQLite walks the date index
    /// from the cursor and stops at the LIMIT. The equivalent `date < ? OR
    /// (date = ? AND ROWID < ?)` led it to collect and sort every older row:
    /// 0.89 s against 2 ms per page over 500k messages.
    ///
    /// SQLite sorts a missing date below every other. Newest first, a page
    /// after a dated message leaves undated ones to `undatedRest`, because
    /// asking for them too (`OR date IS NULL`) loses the range.
    func predicate(descending: Bool, _ alias: String = "m") -> (sql: String, params: [Any]) {
        guard let date else {
            return descending
                ? ("(\(alias).date IS NULL AND \(alias).ROWID < ?)", [messageId])
                : ("(\(alias).date IS NOT NULL OR \(alias).ROWID > ?)", [messageId])
        }
        let op = descending ? "<" : ">"
        return (
            "(\(alias).date \(op)= ? AND (\(alias).date \(op) ? OR \(alias).ROWID \(op) ?))",
            [date, date, messageId]
        )
    }
}

import Foundation

/// Messages in iCloud can sync old history into chat.db long after it was
/// sent, for example on a Mac that was just set up. Those rows get new,
/// high ROWIDs, so a ROWID cursor sees them as new mail.
///
/// chat.db records no arrival time, so a row's arrival is bounded from
/// below by the newest date among the rows before it in ROWID order (the
/// high-water date): it arrived after them, and they arrived no earlier
/// than their own dates. A row dated more than `threshold` before that
/// high-water date therefore arrived at least `threshold` after it was
/// sent. Messages that queued while the Mac slept are dated after the last
/// row seen before the sleep, so they are not late.
///
/// Every row before it counts, in any chat, because a sync can add thousands
/// of old rows in a run. The date index answers that without reading the
/// table: newest first, it skips only what arrived later. Dates in the future
/// do not count, so one such row cannot mark everything after it late.
enum LateHistory {
    static let threshold: TimeInterval = Seconds.hour

    static var thresholdNanoseconds: Int64 { Int64(threshold * 1_000_000_000) }

    static func highWater(db: Database, before rowid: Int64, now: Date = Date()) throws -> Int64? {
        try db.query(
            "SELECT date FROM message WHERE +ROWID < ? AND date <= ? ORDER BY date DESC LIMIT 1",
            params: [rowid, AppleTime.fromDate(now)]
        ) { $0.optionalInt(0) }.first ?? nil
    }

    static func isLate(_ date: Int64?, highWater: Int64?) -> Bool {
        guard let date, let highWater, date > 0 else { return false }
        return highWater - date > thresholdNanoseconds
    }

    /// The ids of the late rows among `rows`, which are in ROWID order.
    static func late(among rows: [(id: Int64, date: Int64?)], db: Database, now: Date = Date()) throws -> Set<Int64> {
        guard let first = rows.first, let last = rows.last else { return [] }
        var highWater = try highWater(db: db, before: first.id, now: now)
        // The newest date to arrive between each row and the one before it.
        var newest = [Int64?](repeating: nil, count: rows.count)
        try db.visit(
            "SELECT ROWID, date FROM message WHERE +ROWID >= ? AND +ROWID < ? AND date > ? AND date <= ?",
            params: [first.id, last.id, highWater ?? Int64.min, AppleTime.fromDate(now)]
        ) { row in
            let id = row.int(0)
            var low = 0
            var high = rows.count - 1
            while low < high {
                let middle = (low + high) / 2
                if rows[middle].id > id { high = middle } else { low = middle + 1 }
            }
            newest[low] = max(newest[low] ?? .min, row.int(1))
        }
        var late = Set<Int64>()
        for (row, arrived) in zip(rows, newest) {
            if let arrived { highWater = max(highWater ?? arrived, arrived) }
            if isLate(row.date, highWater: highWater) { late.insert(row.id) }
        }
        return late
    }
}

import Foundation

struct SearchFilters {
    var words: SearchWords?
    var sender: SenderFilter?
    var isGroup: Bool?
    var has: ContentKind?
    var since: Int64?
    var before: Int64?
    var unansweredHours: Int?
    var mentionsMe = false

    var termsToConfirm: SearchWords? {
        words?.hasTerms == true ? words : nil
    }

    func matches(_ message: MessageRecord) -> Bool {
        if mentionsMe && message.mentionsMe != true { return false }
        guard let words = termsToConfirm else { return true }
        return words.match(message) != nil
    }

    private var keepsEveryNewestMessage: Bool {
        !mentionsMe && words == nil && sender == nil && isGroup == nil && has == nil && before == nil && unansweredHours == nil
    }

    private func apply(to query: QueryBuilder, schema: SchemaCapabilities) {
        query.leftJoin(MessageRecord.senderJoin)
            .where(SQLFragments.notReaction())
            .dates(since: since, before: before)
        words?.prefilter(query, schema: schema)
        if mentionsMe {
            query.where("m.is_from_me = 0 AND instr(m.attributedBody, '\(MessageRecord.mentionKey)') > 0")
        }
        if let sender = unansweredHours == nil ? sender : .me { query.where(sender) }
        if let isGroup { query.where(isGroup ? SQLFragments.isGroup() : SQLFragments.isDirect()) }
        if let has { query.where(SQLFragments.has(has)) }
    }

    func listed(scope: ChatScope, schema: SchemaCapabilities, sort: TimelineOrder,
                cursor: TimelineCursor?, upTo end: TimelineCursor? = nil, limit: Int,
                amongNewest window: Int? = nil) -> (String, [Any]) {
        let query = QueryBuilder().selectMessages(schema, MessageInChat.chatColumns)
        // Exact terms benefit from filtering before sorting. For a broad
        // scan, the date index lets SQLite stop after one page.
        scope.read(query, orderedByMessageDate: schema.hasDateIndex && words?.scansAllText == true)
        apply(to: query, schema: schema)
        if let reached = end?.reachedPredicate(descending: sort == .recentFirst) {
            query.where(reached.sql, params: reached.params)
        }
        if let window {
            query.where("\(scope.messageRowid) IN (SELECT ROWID FROM message ORDER BY date DESC, ROWID DESC LIMIT \(window))")
        }
        return query.leftJoin(MessageRecord.otherHandleJoin)
            .timeline(sort, after: cursor).limit(limit).build()
    }

    /// The message `rows` places after `cursor`, filters other than dates aside.
    func sliceEnd(_ rows: Int, after cursor: TimelineCursor?, sort: TimelineOrder) -> (String, [Any]) {
        let (sql, params) = QueryBuilder().select("m.date", "m.ROWID").from("message m")
            .dates(since: since, before: before).timeline(sort, after: cursor).build()
        return (sql + "\nLIMIT 1 OFFSET \(rows - 1)", params)
    }

    /// Whether a full page out of the newest messages overall is also the
    /// chat's first page. It spares reading and sorting the chat's whole history.
    func mayStartAmongNewest(_ scope: ChatScope, schema: SchemaCapabilities, sort: TimelineOrder, cursor: TimelineCursor?) -> Bool {
        keepsEveryNewestMessage && scope.named != nil && schema.hasDateIndex && sort == .recentFirst && cursor == nil
    }

    func hidden(schema: SchemaCapabilities) -> QueryBuilder {
        let query = QueryBuilder()
        ChatScope.readMemberships(query)
        query.where(SQLFragments.hiddenChat())
        apply(to: query, schema: schema)
        return query
    }
}

struct ScanBudget {
    static let perCall: Duration = .seconds(3)

    var deadline: ContinuousClock.Instant?
    var rows: Int?

    func isSpent(rowsRead: Int) -> Bool {
        if let rows, rowsRead >= rows { return true }
        return deadline.map { ContinuousClock.now >= $0 } ?? false
    }
}

/// `searchedTo` is the timestamp of the last message the scan checked. The
/// page's cursor resumes right after it, so no unchecked message is skipped.
struct SearchScanStop: Equatable {
    let searchedTo: String?
    let rowsRead: Int
}

struct SearchScan {
    struct Page {
        var rows: [MessageInChat] = []
        var cursor: String?
        var stop: SearchScanStop?

        init() {}

        init(first limit: Int, of found: [MessageInChat]) {
            rows = Array(found.prefix(limit))
            cursor = TimelineCursor.next(after: rows.last?.message, pageFull: true)
        }
    }

    let db: Database
    let schema: SchemaCapabilities
    let filters: SearchFilters
    let sort: TimelineOrder
    let pageSize: Int
    var onePerChat = false
    /// Messages the first slice covers. Each later slice covers four times more.
    var firstSlice = 20_000

    private static let newestWindow = 512

    func results(scope: ChatScope, cursor: TimelineCursor?, budget: ScanBudget) throws -> Page {
        try page(scope: scope, cursor: cursor, limit: pageSize, budget: budget)
    }

    /// The hidden chats that hold a match, or nil when time ran out first.
    func hiddenChats(until deadline: ContinuousClock.Instant) throws -> Set<Int64>? {
        do {
            return try Database.$deadline.withValue(deadline) { try findHiddenChats(until: deadline) }
        } catch is Database.DeadlineExceeded {
            return nil
        }
    }

    private func findHiddenChats(until deadline: ContinuousClock.Instant) throws -> Set<Int64> {
        guard ContinuousClock.now < deadline else { throw Database.DeadlineExceeded() }
        let query = filters.hidden(schema: schema)
        var matched = Set<Int64>()
        if (filters.termsToConfirm != nil || filters.mentionsMe), filters.unansweredHours == nil {
            let (sql, params) = query.leftJoin(MessageRecord.otherHandleJoin)
                .selectMessages(schema, MessageInChat.chatColumns).build()
            try db.visit(sql, params: params) { row in
                guard ContinuousClock.now < deadline else { throw Database.DeadlineExceeded() }
                guard !matched.contains(row.int(MessageRecord.columnCount)) else { return }
                let match = MessageInChat(row)
                if filters.matches(match.message) { matched.insert(match.chatId) }
            }
            return matched
        }
        let (sql, params) = query.select("DISTINCT c.ROWID").build()
        let candidates = try db.query(sql, params: params) { row in
            guard ContinuousClock.now < deadline else { throw Database.DeadlineExceeded() }
            return row.int(0)
        }
        guard filters.unansweredHours != nil else { return Set(candidates) }
        for id in candidates {
            let scope = ChatScope(named: id, includeFiltered: true)
            guard ContinuousClock.now < deadline else { throw Database.DeadlineExceeded() }
            let result = try page(scope: scope, cursor: nil, limit: 1, budget: ScanBudget(deadline: deadline))
            guard result.stop == nil else { throw Database.DeadlineExceeded() }
            if !result.rows.isEmpty { matched.insert(id) }
        }
        return matched
    }

    private func page(scope: ChatScope, cursor: TimelineCursor?, limit resultLimit: Int, budget: ScanBudget) throws -> Page {
        if resultLimit < Self.newestWindow, filters.mayStartAmongNewest(scope, schema: schema, sort: sort, cursor: cursor) {
            let (sql, params) = filters.listed(
                scope: scope, schema: schema, sort: sort, cursor: nil, limit: resultLimit + 1, amongNewest: Self.newestWindow)
            let rows = try db.query(sql, params: params, map: MessageInChat.init)
            if rows.count > resultLimit { return Page(first: resultLimit, of: rows) }
        }
        let confirms = filters.mentionsMe || filters.termsToConfirm != nil || filters.unansweredHours != nil || onePerChat
        let fetchLimit = confirms ? max(500, pageSize * 10) : resultLimit + 1
        // One statement over the whole history can outlast the budget without
        // telling how far it got. A slice of the date index is a known distance.
        let slices = scope.named == nil && schema.hasDateIndex
        var sliceRows = firstSlice
        var resumeAt = cursor
        var end: TimelineCursor?
        var startsSlice = slices
        var found = Page()
        var seenChats = Set<Int64>()
        var rowsRead = 0
        var searchedTo: Int64?
        var hasProgress = false

        func stopped() -> Page {
            found.cursor = resumeAt.map { TimelineCursor.encode(date: $0.date, messageId: $0.messageId) }
            found.stop = SearchScanStop(
                searchedTo: TimeUtils.formatISO(AppleTime.toDate(searchedTo)), rowsRead: rowsRead)
            return found
        }

        while true {
            // One more than the page holds tells whether another page follows.
            let remaining = resultLimit + 1 - found.rows.count
            let sliceStart = resumeAt
            func readBatch() throws -> (fetched: [MessageInChat], matches: [MessageInChat]) {
                if startsSlice {
                    end = try sliceEnd(sliceRows, after: sliceStart)
                    startsSlice = false
                }
                let (sql, params) = filters.listed(
                    scope: scope, schema: schema, sort: sort, cursor: sliceStart, upTo: end, limit: fetchLimit)
                let fetched = try db.query(sql, params: params, map: MessageInChat.init)
                var matches: [MessageInChat] = []
                for row in fetched {
                    try Task.checkCancellation()
                    if !filters.matches(row.message) { continue }
                    if onePerChat, !seenChats.insert(row.chatId).inserted { continue }
                    matches.append(row)
                    if filters.unansweredHours == nil && matches.count == remaining { break }
                }
                if let hours = filters.unansweredHours {
                    matches = try UnansweredHeuristics.filterUnanswered(
                        db: db, rows: matches, hours: hours, limit: remaining,
                        text: \.message.text, date: \.message.date, chatId: \.chatId
                    )
                }
                return (fetched, matches)
            }

            // The first batch always finishes, so every call moves the cursor on.
            let batch: (fetched: [MessageInChat], matches: [MessageInChat])
            if hasProgress, let deadline = budget.deadline {
                do {
                    batch = try Database.$deadline.withValue(deadline, operation: readBatch)
                } catch is Database.DeadlineExceeded {
                    return stopped()
                }
            } else {
                batch = try readBatch()
            }
            rowsRead += batch.fetched.count
            found.rows += batch.matches
            if found.rows.count > resultLimit { return Page(first: resultLimit, of: found.rows) }
            if batch.fetched.count == fetchLimit, let last = batch.fetched.last?.message {
                resumeAt = TimelineCursor(date: last.date, messageId: last.id)
                searchedTo = last.date
                if found.rows.count == resultLimit {
                    found.cursor = TimelineCursor.next(after: last, pageFull: true)
                    return found
                }
            } else if let reached = end {
                resumeAt = reached
                startsSlice = true
                // Undated messages come first oldest first and count as no distance.
                if reached.date == nil { continue }
                searchedTo = reached.date
                sliceRows *= 4
            } else {
                guard let rest = resumeAt?.undatedRest(sort) else { return found }
                resumeAt = rest
                continue
            }
            hasProgress = true
            if budget.isSpent(rowsRead: rowsRead) { return stopped() }
        }
    }

    /// Where the next slice ends, or nil when it takes in everything left.
    private func sliceEnd(_ rows: Int, after start: TimelineCursor?) throws -> TimelineCursor? {
        if sort == .oldestFirst, start == nil { return TimelineCursor(date: nil, messageId: .max) }
        if sort == .recentFirst, let start, start.date == nil { return nil }
        let (sql, params) = filters.sliceEnd(rows, after: start, sort: sort)
        let row = try db.query(sql, params: params) { (date: $0.optionalInt(0), id: $0.int(1)) }.first
        return row.flatMap { row in row.date.map { TimelineCursor(date: $0, messageId: row.id) } }
    }
}

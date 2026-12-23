import Foundation

struct SearchFilters {
    var words: SearchWords?
    var sender: SenderFilter?
    var isGroup: Bool?
    var has: ContentKind?
    var since: Int64?
    var before: Int64?
    var unansweredHours: Int?

    var termsToConfirm: SearchWords? {
        words?.hasTerms == true ? words : nil
    }

    private var keepsEveryNewestMessage: Bool {
        words == nil && sender == nil && isGroup == nil && has == nil && before == nil && unansweredHours == nil
    }

    private func apply(to query: QueryBuilder) {
        query.leftJoin(MessageRecord.senderJoin)
            .where(SQLFragments.notReaction())
            .dates(since: since, before: before)
        words?.prefilter(query)
        if let sender = unansweredHours == nil ? sender : .me { query.where(sender) }
        if let isGroup { query.where(isGroup ? SQLFragments.isGroup() : SQLFragments.isDirect()) }
        if let has { query.where(SQLFragments.has(has)) }
    }

    func listed(scope: ChatScope, schema: SchemaCapabilities, sort: TimelineOrder,
                cursor: TimelineCursor?, limit: Int, amongNewest window: Int? = nil) -> (String, [Any]) {
        let query = QueryBuilder().selectMessages(schema, MessageInChat.chatColumns)
        // Exact terms benefit from filtering before sorting. For a broad
        // scan, the date index lets SQLite stop after one page.
        scope.read(query, orderedByMessageDate: schema.hasDateIndex && words?.scansAllText == true)
        apply(to: query)
        if let window {
            query.where("\(scope.messageRowid) IN (SELECT ROWID FROM message ORDER BY date DESC, ROWID DESC LIMIT \(window))")
        }
        return query.leftJoin(MessageRecord.otherHandleJoin)
            .timeline(sort, after: cursor).limit(limit).build()
    }

    /// Whether a full page out of the newest messages overall is also the
    /// chat's first page. It spares reading and sorting the chat's whole history.
    func mayStartAmongNewest(_ scope: ChatScope, schema: SchemaCapabilities, sort: TimelineOrder, cursor: TimelineCursor?) -> Bool {
        keepsEveryNewestMessage && scope.named != nil && schema.hasDateIndex && sort == .recentFirst && cursor == nil
    }

    func hidden() -> QueryBuilder {
        let query = QueryBuilder()
        ChatScope.readMemberships(query)
        query.where(SQLFragments.hiddenChat())
        apply(to: query)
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

/// `searchedTo` is the timestamp of the last message the scan checked.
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
        let query = filters.hidden()
        var matched = Set<Int64>()
        if let words = filters.termsToConfirm, filters.unansweredHours == nil {
            let (sql, params) = query.leftJoin(MessageRecord.otherHandleJoin)
                .selectMessages(schema, MessageInChat.chatColumns).build()
            try db.visit(sql, params: params) { row in
                guard ContinuousClock.now < deadline else { throw Database.DeadlineExceeded() }
                guard !matched.contains(row.int(MessageRecord.columnCount)) else { return }
                let match = MessageInChat(row)
                if words.matches(match.message.text) { matched.insert(match.chatId) }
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
        let confirms = filters.termsToConfirm != nil || filters.unansweredHours != nil || onePerChat
        let fetchLimit = confirms ? max(500, pageSize * 10) : resultLimit + 1
        var resumeAt = cursor
        var found = Page()
        var seenChats = Set<Int64>()
        var rowsRead = 0
        while true {
            let (sql, params) = filters.listed(scope: scope, schema: schema, sort: sort, cursor: resumeAt, limit: fetchLimit)
            let fetched = try db.query(sql, params: params, map: MessageInChat.init)
            rowsRead += fetched.count
            // One more than the page holds tells whether another page follows.
            let remaining = resultLimit + 1 - found.rows.count
            var matches: [MessageInChat] = []
            for row in fetched {
                try Task.checkCancellation()
                if let words = filters.termsToConfirm, !words.matches(row.message.text) { continue }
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
            found.rows += matches
            if found.rows.count > resultLimit { return Page(first: resultLimit, of: found.rows) }
            guard fetched.count == fetchLimit, let last = fetched.last?.message else {
                guard let rest = resumeAt?.undatedRest(sort) else { return found }
                resumeAt = rest
                continue
            }
            if found.rows.count == resultLimit {
                found.cursor = TimelineCursor.next(after: last, pageFull: true)
                return found
            }
            if budget.isSpent(rowsRead: rowsRead) {
                found.cursor = TimelineCursor.next(after: last, pageFull: true)
                found.stop = SearchScanStop(
                    searchedTo: TimeUtils.formatISO(AppleTime.toDate(last.date)), rowsRead: rowsRead)
                return found
            }
            resumeAt = TimelineCursor(date: last.date, messageId: last.id)
        }
    }
}

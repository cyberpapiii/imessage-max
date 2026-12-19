import Foundation

struct SearchFilters {
    var words: SearchWords?
    var sender: SenderFilter?
    var isGroup: Bool?
    var has: String?
    var since: Int64?
    var before: Int64?
    var unansweredHours: Int?

    // Whitespace alone still asks SQLite for text-bearing rows when combined
    // with another filter, but has no words to confirm in Swift.
    var termsToConfirm: SearchWords? {
        words?.hasTerms == true ? words : nil
    }

    private func apply(to query: QueryBuilder) {
        query.leftJoin(MessageRecord.senderJoin)
            .where(SQLFragments.notReaction())
            .dates(since: since, before: before)
        words?.prefilter(query)
        if let sender = unansweredHours == nil ? sender : .me { query.where(sender) }
        if let isGroup { query.where(isGroup ? SQLFragments.isGroup() : SQLFragments.isDirect()) }
        if let has = SQLFragments.has(has) { query.where(has) }
    }

    func listed(scope: ChatScope, schema: SchemaCapabilities, sort: TimelineOrder,
                cursor: TimelineCursor?, limit: Int) -> (String, [Any]) {
        let query = QueryBuilder().selectMessages(schema, MessageInChat.chatColumns)
        // Exact terms benefit from filtering before sorting. For a broad
        // scan, the date index lets SQLite stop after one page.
        scope.read(query, orderedByMessageDate: schema.hasDateIndex && words?.scansAllText == true)
        apply(to: query)
        return query.leftJoin(MessageRecord.otherHandleJoin)
            .timeline(sort, after: cursor).limit(limit).build()
    }

    func hidden() -> QueryBuilder {
        let query = QueryBuilder()
        ChatScope.readMemberships(query)
        query.where(SQLFragments.hiddenChat())
        apply(to: query)
        return query
    }
}

struct SearchScan {
    let db: Database
    let schema: SchemaCapabilities
    let filters: SearchFilters
    let sort: TimelineOrder
    let pageSize: Int

    func results(scope: ChatScope, cursor: TimelineCursor?, deadline: ContinuousClock.Instant) throws
        -> (rows: [MessageInChat], cursor: String?, stop: SearchScanStop?) {
        try page(scope: scope, cursor: cursor, limit: pageSize, deadline: deadline)
    }

    func hiddenChatCount(until deadline: ContinuousClock.Instant) throws -> Int {
        guard ContinuousClock.now < deadline else { throw Database.DeadlineExceeded() }
        let query = filters.hidden()
        if let words = filters.termsToConfirm, filters.unansweredHours == nil {
            let (sql, params) = query.select("c.ROWID, m.text, m.attributedBody").build()
            var matched = Set<Int64>()
            try db.visit(sql, params: params) { row in
                guard ContinuousClock.now < deadline else { throw Database.DeadlineExceeded() }
                let chatId = row.int(0)
                guard !matched.contains(chatId) else { return }
                let text = MessageTextExtractor.extract(text: row.string(1), attributedBody: row.blob(2))
                if words.matches(text) { matched.insert(chatId) }
            }
            return matched.count
        }
        let (sql, params) = query.select("DISTINCT c.ROWID").build()
        let candidates = try db.query(sql, params: params) { row in
            guard ContinuousClock.now < deadline else { throw Database.DeadlineExceeded() }
            return row.int(0)
        }
        guard filters.unansweredHours != nil else { return candidates.count }
        var count = 0
        for id in candidates {
            let scope = ChatScope(named: id, includeFiltered: true)
            guard ContinuousClock.now < deadline else { throw Database.DeadlineExceeded() }
            let result = try page(scope: scope, cursor: nil, limit: 1, deadline: deadline)
            guard result.stop == nil else { throw Database.DeadlineExceeded() }
            if !result.rows.isEmpty { count += 1 }
        }
        return count
    }

    // A fuzzy or many-word search can reject entire SQL pages before its first hit.
    private func page(scope: ChatScope, cursor: TimelineCursor?, limit resultLimit: Int,
              deadline: ContinuousClock.Instant) throws -> (rows: [MessageInChat], cursor: String?, stop: SearchScanStop?) {
        let confirms = filters.termsToConfirm != nil || filters.unansweredHours != nil
        let fetchLimit = confirms ? max(500, pageSize * 10) : pageSize
        var resumeAt = cursor
        var rows: [MessageInChat] = []
        while true {
            let (sql, params) = filters.listed(scope: scope, schema: schema, sort: sort, cursor: resumeAt, limit: fetchLimit)
            let page = try db.query(sql, params: params, map: MessageInChat.init)
            let remaining = resultLimit - rows.count
            var matches: [MessageInChat]
            if let words = filters.termsToConfirm {
                matches = []
                for row in page {
                    try Task.checkCancellation()
                    guard words.matches(row.message.text) else { continue }
                    matches.append(row)
                    if filters.unansweredHours == nil && matches.count == remaining { break }
                }
            } else {
                matches = page
            }
            if let hours = filters.unansweredHours {
                matches = try UnansweredHeuristics.filterUnanswered(
                    db: db, rows: matches, hours: hours, limit: remaining,
                    text: \.message.text, date: \.message.date, chatId: \.chatId
                )
            }
            rows += matches.prefix(remaining)
            if rows.count == resultLimit {
                return (rows, TimelineCursor.next(after: rows.last?.message, pageFull: true), nil)
            }
            guard page.count == fetchLimit, let last = page.last?.message, let date = last.date else {
                return (rows, nil, nil)
            }
            if ContinuousClock.now >= deadline {
                let stop = SearchScanStop(searchedTo: TimeUtils.formatISO(AppleTime.toDate(date)))
                return (rows, TimelineCursor.next(after: last, pageFull: true), stop)
            }
            resumeAt = TimelineCursor(date: date, messageId: last.id)
        }
    }
}

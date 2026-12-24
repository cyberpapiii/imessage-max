import MCP
import XCTest
@testable import iMessageMax

/// 088 #37 and #38.
final class SearchScanTests: XCTestCase {
    /// Text lives only in attributedBody, as on recent macOS.
    private func buriedMatchFixture(match: String, fillers: Int = 1_200) throws -> ToolTestDatabase {
        let fixture = try directChatFixture(name: "search-scan")
        try fixture.execute("BEGIN")
        try fixture.insertMessage(
            rowId: 1, guid: "M1", date: fixtureDay(0), isFromMe: false, handleId: 1,
            attributedBody: typedstreamBlob(payload: Array(match.utf8)))
        try fixture.joinChatMessage(chatId: 1, messageId: 1)
        for row in 2...(fillers + 1) {
            try fixture.insertMessage(
                rowId: row, guid: "M\(row)", date: fixtureDay(0) + Int64(row) * appleMinute, isFromMe: false, handleId: 1,
                attributedBody: typedstreamBlob(payload: Array("filler number \(row)".utf8)))
            try fixture.joinChatMessage(chatId: 1, messageId: row)
        }
        try fixture.execute("COMMIT")
        return fixture
    }

    private func search(_ fixture: ToolTestDatabase, _ arguments: [String: Value]) async throws -> [String: Any] {
        try await callTool("search", arguments, database: fixture.database())
    }

    func testFuzzySearchReadsPastTheFirstFetchInOneCall() async throws {
        let fixture = try buriedMatchFixture(match: "the volcano erupted")
        let page = try await search(fixture, ["query": "volcno", "fuzzy": true, "limit": 1])
        XCTAssertEqual(try itemIds(page, "results"), ["msg_1"])
        XCTAssertEqual(page["total"] as? Int, 1)
        XCTAssertNil(page["partial"])
        XCTAssertNil(page["searched_to"])
    }

    func testAnyWordSearchPastThePrefilterCapReadsPastTheFirstFetch() async throws {
        let fixture = try buriedMatchFixture(match: "the volcano erupted")
        let page = try await search(fixture, ["query": "aa bb cc dd ee ff gg hh volcano"])
        XCTAssertEqual(try itemIds(page, "results"), ["msg_1"])
        XCTAssertNil(page["partial"])
    }

    func testBoundedWordDistance() {
        for (lhs, rhs, distance) in [("cat","cut",1), ("planet","plans",2), ("ab","ba",2),
                                      ("é","e\u{301}",0), ("","x",1), ("kitten","sitting",3),
                                      ("xabc","abc",1), ("abcdef","abXYef",2)] {
            for limit in 1...2 {
                XCTAssertEqual(SearchWords.within(limit, lhs, rhs), distance <= limit)
                XCTAssertEqual(SearchWords.within(limit, rhs, lhs), distance <= limit)
            }
        }
    }

    func testAScanWithNoMatchEndsWithoutACursor() async throws {
        let fixture = try buriedMatchFixture(match: "the volcano erupted")
        let page = try await search(fixture, ["query": "glacr", "fuzzy": true])
        XCTAssertEqual(try itemIds(page, "results"), [])
        XCTAssertEqual(page["more"] as? Bool, false)
        XCTAssertNil(page["cursor"])
        XCTAssertNil(page["partial"], "every message was checked")
    }

    func testASearchOutOfTimeSaysWhereItStoppedAndResumes() async throws {
        let fixture = try buriedMatchFixture(match: "the volcano erupted")
        var cursor: String?
        var stops: [String] = []
        var found: [String] = []
        repeat {
            let page = try await decodeJSONDictionary(from: SearchTool.execute(
                query: "volcno", cursor: cursor, limit: 1, fuzzy: true, scanBudget: .zero,
                db: fixture.database(), resolver: makeSeededResolver()))
            found = try itemIds(page, "results")
            cursor = page["cursor"] as? String
            guard found.isEmpty else { break }
            XCTAssertEqual(page["partial"] as? Bool, true)
            XCTAssertEqual(page["more"] as? Bool, true)
            XCTAssertEqual(page["total"] as? Int, 0)
            let stop = try XCTUnwrap(page["searched_to"] as? String)
            let resumesAt = try XCTUnwrap(TimelineCursor.decode(try XCTUnwrap(cursor)))
            XCTAssertEqual(stop, TimeUtils.formatISO(AppleTime.toDate(resumesAt.date)), "the next page starts where this one stopped")
            if let last = stops.last, stop >= last { return XCTFail("the search did not move back: \(last), then \(stop)") }
            stops.append(stop)
        } while cursor != nil
        XCTAssertEqual(found, ["msg_1"])
        XCTAssertFalse(stops.isEmpty, "the match must lie past the first page")
    }

    func testGroupedResultsAlsoSayWhereTheyStopped() async throws {
        let fixture = try buriedMatchFixture(match: "the volcano erupted")
        let page = try await decodeJSONDictionary(from: SearchTool.execute(
            query: "volcno", format: .groupedByChat, fuzzy: true, scanBudget: .zero,
            db: fixture.database(), resolver: makeSeededResolver()))
        XCTAssertEqual(page["partial"] as? Bool, true)
        XCTAssertNotNil(page["searched_to"] as? String)
        XCTAssertEqual(page["filtered_hidden_incomplete"] as? Bool, true)
        XCTAssertNil(page["filtered_hidden"])
        XCTAssertNotNil(page["cursor"] as? String)
    }

    /// 088 #38: the blob prefilter tried only "iphone", "Iphone" and
    /// "IPHONE", so a row whose text lives in attributedBody as "iPhone"
    /// never reached the Swift check.
    func testMixedCaseWordsInAttributedBodyAreFound() async throws {
        let fixture = try directChatFixture(name: "search-case")
        for (row, text) in [(1, "my new iPhone is here"), (2, "lunch at McDonald's"), (3, "École starts monday at McD")] {
            try fixture.insertMessage(
                rowId: row, guid: "C\(row)", date: fixtureDay(row), isFromMe: false, handleId: 1,
                attributedBody: typedstreamBlob(payload: Array(text.utf8)))
            try fixture.joinChatMessage(chatId: 1, messageId: row)
        }
        for (query, expected) in [
            ("iphone", "msg_1"), ("IPHONE", "msg_1"), ("Iphone", "msg_1"),
            ("mcdonald", "msg_2"), ("MCDONALD", "msg_2"),
            ("école", "msg_3"), ("ÉCOLE", "msg_3"), ("ÉCOLE McD", "msg_3"),
        ] {
            let page = try await search(fixture, ["query": .string(query), "match_all": .bool(true)])
            XCTAssertEqual(try itemIds(page, "results"), [expected], query)
        }
    }

    func testHomeChatLooksUpMembershipsBeforeScreeningChats() throws {
        let fixture = try directChatFixture()
        try fixture.execute("""
            CREATE INDEX chat_idx_is_filtered ON chat(is_filtered);
            CREATE UNIQUE INDEX cmj_pk ON chat_message_join(chat_id, message_id);
            CREATE INDEX cmj_message ON chat_message_join(message_id);
            """)
        let sql = "SELECT \(SQLFragments.homeChat(preferShown: true)) FROM message m"
        let plan = try fixture.database().query("EXPLAIN QUERY PLAN " + sql) { $0.string(3) ?? "" }
        XCTAssertTrue(plan.contains { $0.contains("scmj") && $0.contains("(message_id=?)") }, "\(plan)")
    }

    /// Each page past the first starts from a cursor. Paging within one call
    /// only helps if that page walks the date index from the cursor rather
    /// than sorting every older message.
    func testACursorPageWalksTheDateIndex() throws {
        let fixture = try buriedMatchFixture(match: "the volcano erupted", fillers: 2_000)
        try fixture.execute("""
            CREATE INDEX message_idx_date ON message(date);
            CREATE INDEX chat_message_join_idx_message_id_only ON chat_message_join(message_id);
            ANALYZE;
            """)
        let db = fixture.database()
        let filters = SearchFilters(words: SearchWords("volcno", matchAll: false, fuzzy: true))
        let (sql, params) = filters.listed(
            scope: .byMessage, schema: try db.schema(), sort: .recentFirst,
            cursor: TimelineCursor(date: fixtureDay(0) + 1_500 * appleMinute, messageId: 1_500),
            limit: 500)
        let plan = try db.query("EXPLAIN QUERY PLAN " + sql, params: params) { $0.string(3) ?? "" }
        XCTAssertTrue(plan.contains { $0.contains("USING INDEX message_idx_date (date<?)") }, "\(plan)")
        XCTAssertFalse(plan.contains { $0.contains("TEMP B-TREE FOR ORDER BY") }, "\(plan)")
        XCTAssertFalse(plan.contains { $0.contains("MULTI-INDEX OR") }, "\(plan)")
        let rows = try db.query(sql, params: params, map: MessageInChat.init)
        XCTAssertEqual(rows.first?.message.id, 1_499)
        XCTAssertEqual(rows.count, 500)
    }


    func testEveryTextArgumentMatchesTheSameWay() async throws {
        let fixture = try blobTextFixture(fillerCount: 1, hit: "Meet me at STRASSE 5")
        let db = fixture.database()
        let search = try await callTool("search", ["query": "straße"], database: db)
        XCTAssertEqual(try itemIds(search, "results"), ["msg_1"])
        let messages = try await callTool("get_messages", ["chat_id": "chat1", "contains": "straße"], database: db)
        XCTAssertEqual(try itemIds(messages, "messages"), ["msg_1"])
        let context = try await callTool("get_context", ["chat_id": "chat1", "contains": "straße"], database: db)
        XCTAssertEqual((context["message"] as? [String: Any])?["id"] as? String, "msg_1")
        let chats = try await callTool("find_chat", ["contains_recent": "straße"], database: db)
        XCTAssertEqual(try itemIds(chats, "chats"), ["chat1"])
    }

    // MARK: Slices of the date index

    /// Matches every fifth row, shares dates between rows, and leaves some undated.
    private func slicedFixture(rows: Int = 400) throws -> (fixture: ToolTestDatabase, matches: Set<Int64>) {
        let fixture = try directChatFixture(name: "search-slices")
        var matches = Set<Int64>()
        try fixture.execute("BEGIN")
        for row in 1...rows {
            let hit = row % 5 == 0
            if hit { matches.insert(Int64(row)) }
            try fixture.insertMessage(
                rowId: row, guid: "S\(row)", date: fixtureDay(0) + Int64((row * 7) % rows / 3) * appleMinute,
                isFromMe: false, handleId: 1,
                attributedBody: typedstreamBlob(payload: Array((hit ? "volcano \(row)" : "filler \(row)").utf8)))
            try fixture.joinChatMessage(chatId: 1, messageId: row)
        }
        try fixture.execute("""
            UPDATE message SET date = NULL WHERE ROWID IN (10, 11, 200);
            CREATE INDEX message_idx_date ON message(date);
            COMMIT;
            """)
        return (fixture, matches)
    }

    private func walk(
        _ fixture: ToolTestDatabase, sort: TimelineOrder, firstSlice: Int, pageSize: Int = 7, budget: () -> ScanBudget
    ) throws -> [Int64] {
        let db = fixture.database()
        var scan = SearchScan(
            db: db, schema: try db.schema(), filters: SearchFilters(words: SearchWords("volcano", matchAll: false, fuzzy: false)),
            sort: sort, pageSize: pageSize)
        scan.firstSlice = firstSlice
        var cursor: TimelineCursor?
        var ids: [Int64] = []
        for _ in 0..<2_000 {
            let page = try scan.results(scope: .byMessage, cursor: cursor, budget: budget())
            ids += page.rows.map(\.message.id)
            guard let next = page.cursor else {
                XCTAssertNil(page.stop, "a stopped page must say where to go on")
                return ids
            }
            let resumed = try XCTUnwrap(TimelineCursor.decode(next))
            XCTAssertNotEqual(resumed, cursor, "the page made no progress")
            cursor = resumed
        }
        XCTFail("the scan never ended")
        return ids
    }

    func testSlicesFindWhatOneScanFindsInTheSameOrder() throws {
        let (fixture, matches) = try slicedFixture()
        for sort in TimelineOrder.allCases {
            let whole = try walk(fixture, sort: sort, firstSlice: 100_000) { ScanBudget() }
            XCTAssertEqual(Set(whole), matches)
            XCTAssertEqual(whole.count, matches.count)
            for firstSlice in [1, 2, 13, 399, 400, 401] {
                let sliced = try walk(fixture, sort: sort, firstSlice: firstSlice) { ScanBudget() }
                XCTAssertEqual(sliced, whole, "\(sort) \(firstSlice)")
                let stopped = try walk(fixture, sort: sort, firstSlice: firstSlice) { ScanBudget(deadline: .now) }
                XCTAssertEqual(stopped, whole, "\(sort) \(firstSlice), out of time after each slice")
            }
        }
    }

    /// The deadline lands before, inside and after a statement.
    func testAScanInterruptedAnywhereLosesNothing() throws {
        let (fixture, _) = try slicedFixture(rows: 3_000)
        let whole = try walk(fixture, sort: .recentFirst, firstSlice: 100_000) { ScanBudget() }
        for microseconds in stride(from: 50, through: 6_000, by: 350) {
            let found = try walk(fixture, sort: .recentFirst, firstSlice: 40, pageSize: 100) {
                ScanBudget(deadline: .now + .microseconds(microseconds))
            }
            XCTAssertEqual(found, whole, "\(microseconds) µs")
        }
    }

    func testASearchWithNoMatchThatRunsOutOfTimeIsNotReportedAsEmpty() throws {
        let (fixture, _) = try slicedFixture()
        let db = fixture.database()
        var scan = SearchScan(
            db: db, schema: try db.schema(), filters: SearchFilters(words: SearchWords("glacier", matchAll: false, fuzzy: false)),
            sort: .recentFirst, pageSize: 5)
        scan.firstSlice = 50
        let page = try scan.results(scope: .byMessage, cursor: nil, budget: ScanBudget(deadline: .now))
        XCTAssertTrue(page.rows.isEmpty)
        XCTAssertNotNil(page.cursor)
        XCTAssertNotNil(page.stop?.searchedTo)
    }

    func testASliceIsOneRangeOfTheDateIndex() throws {
        let (fixture, _) = try slicedFixture(rows: 2_000)
        try fixture.execute("CREATE INDEX chat_message_join_idx_message_id_only ON chat_message_join(message_id); ANALYZE;")
        let db = fixture.database()
        let filters = SearchFilters(words: SearchWords("volcano", matchAll: false, fuzzy: false))
        let (sql, params) = filters.listed(
            scope: .byMessage, schema: try db.schema(), sort: .recentFirst,
            cursor: TimelineCursor(date: fixtureDay(0) + 500 * appleMinute, messageId: 1_500),
            upTo: TimelineCursor(date: fixtureDay(0) + 400 * appleMinute, messageId: 900), limit: 500)
        let plan = try db.query("EXPLAIN QUERY PLAN " + sql, params: params) { $0.string(3) ?? "" }
        XCTAssertTrue(plan.contains { $0.contains("message_idx_date (date>? AND date<?)") }, "\(plan)")
    }
}

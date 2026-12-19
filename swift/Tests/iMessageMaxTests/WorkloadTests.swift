import MCP
import XCTest
@testable import iMessageMax

final class WorkloadTests: XCTestCase {
    func testCancelledWaiterNeverStartsOrConsumesASlot() async throws {
        let gate = WorkGate(1)
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let started = expectation(description: "slot occupied")
        let first = Task {
            try await gate.run {
                started.fulfill()
                for await _ in stream { break }
            }
        }
        await fulfillment(of: [started], timeout: 5)
        let waiter = Task { try await gate.run { XCTFail("cancelled work ran") } }
        let until = ContinuousClock.now + .seconds(5)
        while await gate.queued == 0 && ContinuousClock.now < until { await Task.yield() }
        let queued = await gate.queued
        XCTAssertEqual(queued, 1)
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("missing cancellation")
        } catch is CancellationError {}
        continuation.finish()
        try await first.value
        let next = try await gate.run { 42 }
        XCTAssertEqual(next, 42)
    }

    func testReaderReuseSeesNewCommitsAndReleasesOnDemand() throws {
        let fixture = try directChatFixture(name: "reuse")
        let db = fixture.database()
        let scope = Database.CallScope()
        try Database.$currentCall.withValue(scope) {
            func count() throws -> [Int64] { try db.query("SELECT count(*) FROM message") { $0.int(0) } }
            XCTAssertEqual(try count(), [0])
            try fixture.execute("INSERT INTO message(ROWID,guid) VALUES(1,'new')")
            XCTAssertEqual(try count(), [1])
            XCTAssertEqual(scope.counts.opens, 1)
            scope.releaseReader()
            XCTAssertEqual(try count(), [1])
            XCTAssertEqual(scope.counts.opens, 2)
        }
    }

    func testIndexedHistoryFallsBackForSparseChatWithTiedDates() async throws {
        let fixture = try directChatFixture(name: "sparse")
        try fixture.execute("""
            WITH RECURSIVE seq(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM seq WHERE x < 600)
            INSERT INTO message(ROWID,guid,text,date,is_from_me,handle_id,associated_message_type)
            SELECT x,'m'||x,'volcano',800000000000000000,0,1,0 FROM seq;
            INSERT INTO chat_message_join VALUES(1,1),(1,600);
            CREATE INDEX message_idx_date ON message(date);
            """)
        let db = fixture.database()
        XCTAssertTrue(try db.schema().hasDateIndex)
        let args: [String: Value] = ["chat_id": "chat1", "limit": 2]
        let standard = try await callTool("get_messages", args, database: db)
        let brief = try await callTool("get_messages", args.merging(["detail": "minimal"]) { $1 }, database: db)
        let ids = try itemIds(standard, "messages")
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(try itemIds(brief, "messages"), ids)
        XCTAssertNil(try decodeJSONArray(brief["messages"]).first?["session_id"])
        XCTAssertEqual(try decodeJSONArray(brief["sessions"]).count, 0)
        let invalid = try await callTool("get_messages", ["chat_id": "chat1", "detail": true], database: db)
        XCTAssertEqual(invalid["error"] as? String, "invalid_detail")
        let search = try await callTool("search", ["query": "volcano", "detail": "minimal"], database: db)
        let hits = try decodeJSONArray(search["results"])
        XCTAssertEqual(hits.count, 2)
        XCTAssertNil(hits.first?["ago"])
        XCTAssertNotNil(hits.first?["ts"])
    }

    func testDeadlineStopsAnAggregateBeforeTheFirstRow() throws {
        let fixture = try directChatFixture(name: "deadline")
        let db = fixture.database()
        let scope = Database.CallScope()
        try Database.$currentCall.withValue(scope) {
            XCTAssertThrowsError(try Database.$deadline.withValue(.now) {
                try db.query("""
                    WITH RECURSIVE seq(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM seq WHERE x < 100000)
                    SELECT sum(x) FROM seq
                    """) { $0.int(0) }
            }) { XCTAssertTrue($0 is Database.DeadlineExceeded) }
            XCTAssertEqual(try db.query("SELECT 1") { $0.int(0) }, [1])
        }
    }

    func testNativeBlocksMatchSDKEncoding() throws {
        let blocks: [Tool.Content] = [.plainText("🧪"), .plainImage(data: Data([0]), mimeType: "image/png")]
        let sdk = try XCTUnwrap(JSONRPC.jsonValue(encoding: blocks) as? NSArray)
        XCTAssertEqual(ToolCallDispatch.contentJSON(blocks) as NSArray, sdk)
    }
}

import MCP
import XCTest
@testable import iMessageMax

final class DatabaseCancellationTests: XCTestCase {
    func testAQueryStopsAtTheNextRowOnceItsTaskIsCancelled() async throws {
        let fixture = try ToolTestDatabase(name: "db-cancel")
        let db = fixture.database()
        // Swift 6.3, which CI uses, cannot check a Task that uses `Self`.
        let sql = Self.counting(to: 1_000_000, "SELECT x FROM c")
        let rows = Box(0)
        let firstRow = TestGate()
        let cancelled = TestGate()
        let task = Task {
            try db.visit(sql) { _ in
                rows.update { $0 += 1 }
                if !firstRow.isOpen {
                    firstRow.open()
                    cancelled.block()
                }
            }
        }
        let started = await firstRow.wait()
        XCTAssertTrue(started)
        task.cancel()
        cancelled.open()

        do {
            try await task.value
            XCTFail("a cancelled query finished")
        } catch DatabaseError.cancelled {}
        XCTAssertEqual(rows.current, 1)
    }

    /// The cancelled query yields one row and then computes for far longer
    /// than the bound without another, so only an interrupt ends it in time.
    /// Both calls are in the middle of a query when the first is cancelled.
    func testCancellingOneToolCallInterruptsItsQueryAndLeavesAConcurrentCallRunning() async throws {
        let fixture = try ToolTestDatabase(name: "db-cancel-dispatch")
        let db = fixture.database()
        let cancelIssued = TestGate()
        func counter(_ name: String, to limit: Int, running: TestGate) -> ToolDefinition {
            fakeTool(named: name) { _ in
                let rows = try db.query(Self.counting(to: limit, "SELECT 0 UNION ALL SELECT count(*) FROM c")) { row in
                    if !running.isOpen {
                        running.open()
                        cancelIssued.block()
                    }
                    return row.int(0)
                }
                return [.plainText("\(rows[1])")]
            }
        }
        let endlessRunning = TestGate()
        let shortRunning = TestGate()
        let catalog = ToolCatalog([
            counter("endless", to: 200_000_000, running: endlessRunning),
            counter("short", to: 100_000, running: shortRunning),
        ])

        let cancelled = Task { await ToolCallDispatch.execute(name: "endless", arguments: nil, lane: .legacyStdio, catalog: catalog) }
        let bystander = Task { await ToolCallDispatch.execute(name: "short", arguments: nil, lane: .legacyStdio, catalog: catalog) }
        let bothRunning = await eventually { endlessRunning.isOpen && shortRunning.isOpen }
        XCTAssertTrue(bothRunning)
        let start = ContinuousClock.now
        cancelled.cancel()
        cancelIssued.open()

        guard case .completed(_, isError: true) = await cancelled.value else {
            return XCTFail("the cancelled call should end in a tool error")
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10), "the query ran on after its call was cancelled")
        guard case .completed(let content, isError: false) = await bystander.value,
            case .text(let text, _, _) = content.first
        else {
            return XCTFail("the concurrent call should finish normally")
        }
        XCTAssertEqual(text, "100000")
    }

    private static func counting(to limit: Int, _ select: String) -> String {
        "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < \(limit)) \(select)"
    }
}

private extension TestGate {
    /// For a row callback, which cannot suspend.
    func block() {
        let deadline = ContinuousClock.now + .seconds(10)
        while !isOpen, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.005) }
    }
}

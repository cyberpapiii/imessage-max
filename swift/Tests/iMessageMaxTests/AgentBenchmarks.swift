import Foundation
import MCP
import Synchronization
import XCTest
@testable import iMessageMax

final class AgentBenchmarks: XCTestCase {
    func testSyntheticWorkloads() async throws {
        guard ProcessInfo.processInfo.environment["IMAX_BENCH"] == "1" else { throw XCTSkip("Opt-in integration run") }
        let count = Int(ProcessInfo.processInfo.environment["IMAX_ROWS"] ?? "") ?? 10_000
        let fixture = try directChatFixture(name: "agent-benchmark")
        defer { withExtendedLifetime(fixture) {} }
        try fixture.execute("""
            WITH RECURSIVE seq(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM seq WHERE x < \(count))
            INSERT INTO message(ROWID,guid,text,date,is_from_me,handle_id,associated_message_type)
            SELECT x,'m'||x,CASE WHEN x % 250 = 0 THEN 'volcano' ELSE 'short ordinary filler message' END,
                   800000000000000000+x*1000000000,0,1,0 FROM seq;
            INSERT INTO chat_message_join SELECT 1,ROWID FROM message;
            CREATE UNIQUE INDEX cmj ON chat_message_join(chat_id,message_id);
            CREATE INDEX msg ON chat_message_join(message_id);
            CREATE INDEX message_idx_date ON message(date);
            CREATE INDEX replies ON message(thread_originator_guid);
            CREATE INDEX reactions ON message(associated_message_guid);
            ANALYZE;
            """)
        let catalog = ToolCatalog(database: fixture.database(), resolver: makeSeededResolver(), access: makeTestMessagesAccess())
        let counts = Mutex((calls: 0, queries: 0, opens: 0))
        let counted = ToolCatalog(["get_messages", "search"].compactMap(catalog.definition(named:)).map { definition in
            ToolDefinition(
                name: definition.tool.name, description: "", inputSchema: definition.tool.inputSchema, gate: definition.gate
            ) { arguments in
                let content = try await definition.handler(arguments)
                let call = Database.currentCall?.counts
                counts.withLock {
                    $0.calls += 1
                    $0.queries += call?.queries ?? 0
                    $0.opens += call?.opens ?? 0
                }
                return content
            }
        })
        print("BENCH catalog bytes=\(try JSONEncoder().encode(catalog.tools).count) rows=\(count)")
        let cases: [(String, String, [String: Value], Int)] = [
            ("history", "get_messages", ["chat_id": "chat1", "limit": 25], 1),
            ("exact", "search", ["query": "volcano", "limit": 5], 1),
            ("fuzzy", "search", ["query": "volcno", "limit": 5, "fuzzy": true], 1),
            ("minimal", "get_messages", ["chat_id": "chat1", "limit": 25, "detail": "minimal"], 1),
            ("parallel", "get_messages", ["chat_id": "chat1", "limit": 25], 8)
        ]
        for (label, name, args, width) in cases {
            counts.withLock { $0 = (0, 0, 0) }
            var times: [Double] = []
            var bytes = 0
            for index in 0..<33 {
                let start = ContinuousClock.now
                bytes = try await withThrowingTaskGroup(of: Int.self) { group in
                    for _ in 0..<width {
                        group.addTask {
                            let reply = await ToolCallDispatch.execute(name: name, arguments: args, lane: .modern(transport: "stdio"), catalog: counted)
                            guard case .completed(let content, false) = reply else { throw BenchmarkError.invalid }
                            let result = ToolCallDispatch.resultJSON(content: content, isError: false)
                            let body = result["structuredContent"] as? [String: Any]
                            let key = name == "search" ? "results" : "messages"
                            guard (body?[key] as? [Any])?.count == (name == "search" ? 5 : 25) else { throw BenchmarkError.invalid }
                            return try JSONSerialization.data(withJSONObject: result).count
                        }
                    }
                    var sum = 0
                    for try await value in group { sum += value }
                    return sum / width
                }
                let elapsed = (ContinuousClock.now - start).components
                if index >= 3 { times.append(Double(elapsed.seconds)*1000 + Double(elapsed.attoseconds)/1e15) }
            }
            let (calls, queries, opens) = counts.withLock { ($0.calls, $0.queries / max($0.calls, 1), $0.opens / max($0.calls, 1)) }
            XCTAssertEqual(calls, 33 * width)
            times.sort()
            print("BENCH \(label) width=\(width) n=30 p50_ms=\(times[14]) p95_ms=\(times[28]) bytes=\(bytes) queries=\(queries) reader_opens=\(opens)")
        }
    }
    private enum BenchmarkError: Error { case invalid }
}
